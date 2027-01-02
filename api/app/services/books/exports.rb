# frozen_string_literal: true

require "digest"
require "json"

module Books
  # Coordinates QuickBooks file exports: remembers each client's edition,
  # verifies live payroll before and after writing, assigns stable per-client
  # journal numbers, guards every download/retry/withdrawal with one seen_token
  # digest recomputed under lock, tracks prior exported revisions across
  # withdraw/re-sign cycles, records every download, and tracks per-entry
  # import outcomes.
  module Exports
    MAX_ENTRIES_PER_EXPORT = 50
    SIGNED_ENTRIES_PAGE_SIZE = 50
    RECENT_BATCHES_LIMIT = 25

    class AlreadyExported < Write::Conflict
      attr_reader :entries, :code

      def initialize(message, entries: [], code: "already_exported")
        @entries = entries
        @code = code
        super(message)
      end
    end

    class PayrollChanged < Write::Invalid
      attr_reader :entries

      def initialize(message, entries: [])
        @entries = entries
        super(message)
      end
    end

    Download = Data.define(:batch, :result)

    module_function

    def index(company:, user: nil, before_batch_id: nil, before_entry_id: nil)
      if before_batch_id.present?
        cursor = Integer(before_batch_id, exception: false)
        raise Write::Invalid, "Invalid download cursor." unless cursor&.positive?

        page, has_more = load_batches_page(company, before_id: cursor)
        return { batches: page, has_more_batches: has_more }
      end

      if before_entry_id.present?
        cursor = Integer(before_entry_id, exception: false)
        raise Write::Invalid, "Invalid entry cursor." unless cursor&.positive?

        standing, has_more_entries = load_standing_entries_page(company, before_id: cursor)
        serialized, = serialize_standing_entries(company:, user:, standing:)
        return { signed_entries: serialized, has_more_entries: has_more_entries }
      end

      setting = BooksExportSetting.find_by(company_id: company.id)
      edition = setting&.edition || BooksExportSetting::DEFAULT_EDITION

      standing, has_more_entries = load_standing_entries_page(company)
      serialized, periods, names, states = serialize_standing_entries(company:, user:, standing:)
      standing_ids = standing.map(&:id)
      batches, has_more_batches = load_batches_page(
        company,
        known_periods: periods,
        known_names: names,
        known_standing_ids: standing_ids,
        known_states: states
      )

      {
        edition: edition,
        can_export: !Current.impersonated_session?,
        max_entries_per_export: MAX_ENTRIES_PER_EXPORT,
        signed_entries: serialized,
        has_more_entries: has_more_entries,
        batches: batches,
        has_more_batches: has_more_batches
      }
    end

    def update_edition!(user:, company:, edition:)
      edition = edition.to_s
      raise Write::Invalid, "Choose QuickBooks Online or QuickBooks Desktop." unless BooksExportSetting::EDITIONS.include?(edition)

      Write.call(user: user, company: company) do |actor, locked, switch|
        setting = save_edition_under_lock!(actor, locked, switch, edition)
        { edition: setting.edition }
      end
    end

    def export!(user:, company:, edition:, entries: nil, retry_batch_id: nil)
      edition = edition.to_s
      raise Write::Invalid, "Choose QuickBooks Online or QuickBooks Desktop." unless BooksExportSetting::EDITIONS.include?(edition)

      requested = parse_export_entries(entries: entries)
      ids = requested.keys
      raise Write::Invalid, "Choose at least one signed entry to download." if ids.empty?
      raise Write::Invalid, "Choose at most #{MAX_ENTRIES_PER_EXPORT} entries at a time." if ids.size > MAX_ENTRIES_PER_EXPORT

      copies = BooksSignedEntry.where(company_id: company.id, id: ids).includes(:event).to_a
      if copies.size != ids.size
        raise ActiveRecord::RecordNotFound, "One of those signed entries could not be found."
      end
      if copies.any?(&:withdrawn?)
        raise Write::Invalid, "A withdrawn entry can't be put in a QuickBooks file. Choose current signed entries only."
      end

      periods = pay_period_info(company, copies.map(&:pay_period_id))
      labels = copies.to_h { |copy| [ copy.id, payday_label(copy, periods[copy.pay_period_id]) ] }

      # Re-read payroll fresh BEFORE taking Books::Write lock (never read payroll inside the lock).
      verify_live_payroll!(user:, company:, copies:, periods:)

      reader = ExportReader.new(company: company)
      export_entries = reader.read(copies, periods: periods)
      ordered_ids = export_entries.map(&:signed_entry_id)

      download = Write.call(user: user, company: company) do |actor, locked, switch|
        fresh_copies = BooksSignedEntry.where(company_id: locked.id, id: ordered_ids).includes(:event).index_by(&:id)
        if fresh_copies.size != ordered_ids.size || fresh_copies.values.any?(&:withdrawn?)
          raise Write::Conflict, "One of these entries was withdrawn while the file was being prepared. Reload and try again."
        end

        ordered_copies = ordered_ids.map { |id| fresh_copies.fetch(id) }
        re_export_map = classify_exports!(
          company: locked,
          copies: ordered_copies,
          periods: periods,
          requested: requested,
          retry_batch_id: retry_batch_id
        )
        journal_numbers = assign_journal_numbers!(locked, ordered_ids)

        numbered_entries = export_entries.map { |entry| entry.with(journal_number: journal_numbers.fetch(entry.signed_entry_id)) }
        writer = edition == "quickbooks_desktop" ? QuickbooksDesktopIif : QuickbooksOnlineCsv
        result = writer.write(numbered_entries, labels: labels)

        save_edition_under_lock!(actor, locked, switch, edition, audit_if_unchanged: false)

        batch = BooksExportBatch.create!(
          company: locked,
          edition: edition,
          filename: result.filename,
          file_count: result.files.size,
          row_count: result.row_count,
          entry_count: numbered_entries.size,
          debit_cents: numbered_entries.sum(&:debit_cents),
          credit_cents: numbered_entries.sum(&:credit_cents),
          file_fingerprint: result.file_fingerprint,
          file_fingerprints: result.files.map do |file|
            { "filename" => file.filename, "sha256" => file.sha256, "rows" => file.rows, "journal_numbers" => file.journal_numbers }
          end,
          downloaded_by: actor,
          downloaded_by_name: actor.name
        )

        numbered_entries.each do |entry|
          re_export, reason = re_export_map.fetch(entry.signed_entry_id)
          BooksExportBatchEntry.create!(
            company: locked,
            export_batch: batch,
            signed_entry_id: entry.signed_entry_id,
            journal_number: entry.journal_number,
            part_index: result.entry_parts.fetch(entry.signed_entry_id),
            row_count: entry.lines.size,
            debit_cents: entry.debit_cents,
            credit_cents: entry.credit_cents,
            re_export: re_export,
            re_export_reason: reason,
            import_status: "downloaded"
          )
        end

        Write.audit!(actor, locked, switch, "books_export_batch#create", batch,
          subject: "#{edition_label(edition)} file (#{numbered_entries.size} #{numbered_entries.one? ? 'entry' : 'entries'})",
          edition: edition, entry_count: numbered_entries.size, file_count: result.files.size, row_count: result.row_count,
          debit_cents: batch.debit_cents, credit_cents: batch.credit_cents, file_fingerprint: result.file_fingerprint,
          journal_numbers: numbered_entries.map(&:journal_number), retry_batch_id: retry_batch_id)

        Download.new(batch: batch, result: result)
      end

      # Re-read payroll after the write (just like SignOff.sign!). Any failure
      # here marks the unsent batch entries as not_sent and returns no file,
      # naming the payday.
      begin
        verify_live_payroll!(user:, company:, copies:, periods:)
      rescue StandardError => error
        mark_unsent_after_second_read!(user: user, company: company, batch_id: download.batch.id, error: error)
        raise if error.is_a?(PayrollChanged) || error.is_a?(Write::Invalid)

        names = copies.map { |copy| labels[copy.id] }.uniq.join(", ")
        raise Write::Invalid, "#{names}: Could not verify payroll before sending the file. No file was sent — reload and try again."
      end

      # Recheck under lock that nobody marked this batch (e.g. "I never got this file")
      # while the second payroll verification was running. Because the server never
      # sent the file, mark the whole batch not_sent inside the lock and log what
      # mark was overwritten before refusing.
      aborted_before_send = Write.call(user: user, company: company) do |actor, locked, switch|
        rows = BooksExportBatchEntry.where(company_id: locked.id, export_batch_id: download.batch.id).order(:id).to_a
        changed = rows.reject { |row| row.import_status == "downloaded" }
        next false if changed.empty?

        prior_marks = changed.map do |row|
          {
            journal_number: row.journal_number,
            status: row.import_status,
            by: row.import_status_updated_by_name,
            at: row.import_status_updated_at&.iso8601
          }
        end
        ActiveRecord::Base.connection.execute("SET LOCAL app.books_export_abort_unsent = 'true'")
        now = Time.current
        rows.each do |row|
          next if row.import_status == "not_sent"

          row.update!(
            import_status: "not_sent",
            import_note: "No file was sent: download status changed before the file was sent.",
            import_status_updated_by: actor,
            import_status_updated_by_name: actor.name,
            import_status_updated_at: now
          )
        end
        Write.audit!(actor, locked, switch, "books_export_batch#aborted_not_sent", download.batch,
          subject: "No file was sent for #{download.batch.filename}",
          edition: download.batch.edition,
          reason: "status_changed_before_send",
          prior_marks: prior_marks)
        true
      end
      if aborted_before_send
        names = copies.map { |copy| labels[copy.id] }.uniq.join(", ")
        raise Write::Conflict, "#{names}: This download's status changed before the file was sent. No file was sent — reload and check Recent downloads."
      end

      download
    end

    def update_import_status!(user:, company:, batch_id:, entries: [], mark_waiting_imported: false, mark_never_arrived: false, change_refused: false)
      if mark_never_arrived
        return mark_batch_never_arrived!(user: user, company: company, batch_id: batch_id)
      end
      if mark_waiting_imported
        return mark_waiting_batch_imported!(user: user, company: company, batch_id: batch_id)
      end

      updates = Array(entries)
      raise Write::Invalid, "Choose at least one entry to update." if updates.empty?

      parsed = updates.map do |item|
        hash = item.to_h.symbolize_keys
        signed_entry_id = Integer(hash[:signed_entry_id], exception: false)
        status = hash[:status].to_s
        note = hash[:note].to_s.delete("\0").strip.presence
        unless signed_entry_id && BooksExportBatchEntry::STAFF_IMPORT_STATUSES.include?(status)
          raise Write::Invalid, "Each entry must be marked imported, refused, or not imported yet."
        end
        raise Write::Invalid, "Enter a note of up to 500 characters." if note && note.length > 500

        { signed_entry_id: signed_entry_id, status: status, note: (status == "refused" ? note : nil) }
      end

      Write.call(user: user, company: company) do |actor, locked, switch|
        batch = BooksExportBatch.where(company_id: locked.id).includes(:batch_entries).find(batch_id)
        by_entry = batch.batch_entries.index_by(&:signed_entry_id)
        now = Time.current

        changed_numbers = []
        parsed.each do |update|
          row = by_entry[update[:signed_entry_id]]
          raise Write::Invalid, "One of those entries is not in this download." unless row
          if row.import_status == "not_sent"
            raise Write::Invalid, "No file was sent for this entry, so its QuickBooks import status can't be updated."
          end
          if row.import_status == "never_arrived" && !BooksExportBatchEntry::NEVER_ARRIVED_CORRECTION_STATUSES.include?(update[:status])
            raise Write::Invalid, "A file marked never arrived can only be corrected to imported or refused."
          end
          if %w[refused never_arrived].include?(row.import_status) && update[:status] != row.import_status && !change_refused
            raise Write::Invalid, "Refused or never-arrived entries can only be changed from the per-entry import results dialog."
          end

          previous_status = row.import_status
          if update[:status] == "downloaded"
            row.update!(
              import_status: "downloaded",
              import_note: nil,
              import_status_updated_by: nil,
              import_status_updated_by_name: nil,
              import_status_updated_at: nil
            )
          else
            row.update!(
              import_status: update[:status],
              import_note: update[:note],
              import_status_updated_by: actor,
              import_status_updated_by_name: actor.name,
              import_status_updated_at: now
            )
          end
          changed_numbers << { journal_number: row.journal_number, from: previous_status, status: row.import_status }
        end

        Write.audit!(actor, locked, switch, "books_export_batch#import_status", batch,
          subject: "QuickBooks import status for #{batch.filename}",
          edition: batch.edition, updates: changed_numbers)

        { batch: serialize_single_batch(locked, batch.reload) }
      end
    end

    def mark_waiting_batch_imported!(user:, company:, batch_id:)
      Write.call(user: user, company: company) do |actor, locked, switch|
        batch = BooksExportBatch.where(company_id: locked.id).includes(:batch_entries).find(batch_id)
        waiting = batch.batch_entries.select { |row| row.import_status == "downloaded" }
        raise Write::Invalid, "There are no waiting entries left in this download." if waiting.empty?

        now = Time.current
        changed_numbers = waiting.map do |row|
          row.update!(
            import_status: "imported",
            import_note: nil,
            import_status_updated_by: actor,
            import_status_updated_by_name: actor.name,
            import_status_updated_at: now
          )
          { journal_number: row.journal_number, status: "imported" }
        end

        Write.audit!(actor, locked, switch, "books_export_batch#import_status", batch,
          subject: "QuickBooks import status for #{batch.filename}",
          edition: batch.edition, mode: "mark_waiting_imported", updates: changed_numbers)

        { batch: serialize_single_batch(locked, batch.reload) }
      end
    end

    def mark_batch_never_arrived!(user:, company:, batch_id:)
      Write.call(user: user, company: company) do |actor, locked, switch|
        batch = BooksExportBatch.where(company_id: locked.id).includes(:batch_entries).find(batch_id)
        unless batch.batch_entries.any? && batch.batch_entries.all? { |row| row.import_status == "downloaded" }
          raise Write::Invalid, "Only a download where every entry is still waiting can be marked never arrived."
        end

        now = Time.current
        batch.batch_entries.each do |row|
          row.update!(
            import_status: "never_arrived",
            import_note: nil,
            import_status_updated_by: actor,
            import_status_updated_by_name: actor.name,
            import_status_updated_at: now
          )
        end

        Write.audit!(actor, locked, switch, "books_export_batch#mark_never_arrived", batch,
          subject: "Marked #{batch.filename} never arrived",
          edition: batch.edition,
          journal_numbers: batch.batch_entries.map(&:journal_number))

        { batch: serialize_single_batch(locked, batch.reload) }
      end
    end

    def mark_unsent_after_second_read!(user:, company:, batch_id:, error:)
      note = if error.is_a?(PayrollChanged)
        "No file was sent: payroll changed while preparing the file."
      else
        "No file was sent: payroll could not be verified before sending the file."
      end

      Write.call(user: user, company: company) do |actor, locked, switch|
        batch = BooksExportBatch.where(company_id: locked.id).includes(:batch_entries).find(batch_id)
        now = Time.current
        batch.batch_entries.each do |row|
          row.update!(
            import_status: "not_sent",
            import_note: note,
            import_status_updated_by: actor,
            import_status_updated_by_name: actor.name,
            import_status_updated_at: now
          )
        end
        Write.audit!(actor, locked, switch, "books_export_batch#aborted_not_sent", batch,
          subject: "No file was sent for #{batch.filename}", edition: batch.edition, error_class: error.class.name)
      end
    end

    # One authoritative state computation for a set of signed entries:
    # computes each entry's export summary, every earlier revision's sent
    # downloads, and one deterministic `seen_token` digest covering the entry's
    # latest sent download id & marking, every sent download's marking, and
    # every earlier version's journal number & marking.
    def export_states_for(company, copies)
      list = Array(copies).compact
      return {} if list.empty?

      ids = list.map(&:id).uniq
      numbers = BooksJournalNumber.where(company_id: company.id, signed_entry_id: ids)
        .pluck(:signed_entry_id, :journal_number).to_h
      rows_by_entry = BooksExportBatchEntry.sent.where(company_id: company.id, signed_entry_id: ids)
        .includes(:export_batch)
        .order(:id)
        .group_by(&:signed_entry_id)

      identities = list.map { |copy| identity_key(copy) }.uniq
      period_ids = list.map(&:pay_period_id).uniq
      siblings = BooksSignedEntry.where(company_id: company.id, pay_period_id: period_ids)
        .select(:id, :pay_period_id, :kind, :source_id)
        .select { |sibling| identities.include?(identity_key(sibling)) }
      siblings_by_identity = siblings.group_by { |sibling| identity_key(sibling) }

      other_sibling_ids = siblings.map(&:id) - ids
      rows_by_sibling = if other_sibling_ids.empty?
        rows_by_entry
      else
        extra = BooksExportBatchEntry.sent.where(company_id: company.id, signed_entry_id: other_sibling_ids)
          .includes(:export_batch)
          .order(:id)
          .group_by(&:signed_entry_id)
        rows_by_entry.merge(extra)
      end

      list.each_with_object({}) do |copy, out|
        sent_rows = rows_by_entry[copy.id] || []
        latest = sent_rows.last
        imported_row = sent_rows.find { |row| row.import_status == "imported" }
        all_refused = sent_rows.any? && sent_rows.all? { |row| row.import_status == "refused" }
        unmarked_row = sent_rows.reverse.find { |row| row.import_status == "downloaded" }
        never_arrived_row = sent_rows.reverse.find { |row| row.import_status == "never_arrived" }
        status = if sent_rows.empty?
          "not_exported"
        elsif imported_row
          "imported"
        elsif all_refused
          "refused"
        elsif unmarked_row
          "downloaded"
        else
          "never_arrived"
        end
        focus = imported_row || unmarked_row || never_arrived_row || latest

        prior_siblings = (siblings_by_identity[identity_key(copy)] || []).reject { |s| s.id == copy.id }.sort_by(&:id)
        prior_raw_rows = []
        prior_revisions = []
        prior_siblings.each do |sibling|
          s_rows = rows_by_sibling[sibling.id]
          next if s_rows.blank?

          prior_raw_rows.concat(s_rows)
          s_latest = s_rows.last
          s_all_refused = s_rows.all? { |row| row.import_status == "refused" }
          s_imported = s_rows.find { |row| row.import_status == "imported" }
          s_unmarked = s_rows.reverse.find { |row| row.import_status == "downloaded" }
          s_never_arrived = s_rows.reverse.find { |row| row.import_status == "never_arrived" }
          s_status = if s_imported
            "imported"
          elsif s_all_refused
            "refused"
          elsif s_unmarked
            "downloaded"
          else
            "never_arrived"
          end
          focus_row = s_imported || s_unmarked || s_never_arrived || s_latest
          prior_revisions << {
            signed_entry_id: sibling.id,
            journal_number: s_latest.journal_number,
            import_status: s_status,
            all_refused: s_all_refused,
            by: focus_row.export_batch.downloaded_by_name,
            marked_by: s_never_arrived&.import_status_updated_by_name,
            marked_at: s_never_arrived&.import_status_updated_at&.iso8601,
            updated_by: focus_row.import_status_updated_by_name,
            at: focus_row.export_batch.created_at.iso8601
          }
        end
        prior_revisions.sort_by! { |item| item[:at] }.reverse!

        token = seen_token_for(entry_id: copy.id, sent_rows: sent_rows, prior_rows: prior_raw_rows)

        out[copy.id] = {
          journal_number: numbers[copy.id],
          export_status: status,
          export_count: sent_rows.size,
          seen_token: token,
          focus_row: focus,
          latest_export: focus && {
            batch_id: focus.export_batch_id,
            edition: focus.export_batch.edition,
            by: focus.export_batch.downloaded_by_name,
            at: focus.export_batch.created_at.iso8601,
            import_status: focus.import_status,
            import_note: focus.import_note,
            import_status_updated_by: focus.import_status_updated_by_name,
            import_status_updated_at: focus.import_status_updated_at&.iso8601,
            re_export: focus.re_export
          },
          sent_rows: sent_rows,
          prior_revision_exports: prior_revisions
        }
      end
    end

    def seen_token_for(entry_id:, sent_rows:, prior_rows:)
      latest = sent_rows.last
      payload = {
        v: 1,
        entry_id: entry_id,
        latest: latest ? [ latest.export_batch_id, latest.import_status ] : nil,
        sent: sent_rows.map { |row| [ row.export_batch_id, row.id, row.import_status ] },
        prior: prior_rows.map { |row| [ row.signed_entry_id, row.journal_number, row.id, row.import_status ] }
      }
      Digest::SHA256.hexdigest(JSON.generate(payload))[0, 24]
    end

    # Bounded export summary for a set of signed_entry_ids (sent downloads only).
    def summary_for(company, signed_entry_ids)
      ids = Array(signed_entry_ids).compact.uniq
      return {} if ids.empty?

      copies = BooksSignedEntry.where(company_id: company.id, id: ids)
        .select(:id, :pay_period_id, :kind, :source_id).to_a
      states = export_states_for(company, copies)
      ids.index_with do |id|
        state = states[id]
        next { journal_number: nil, export_status: "not_exported", export_count: 0, latest_export: nil, seen_token: nil } unless state

        state.slice(:journal_number, :export_status, :export_count, :latest_export, :seen_token)
      end
    end

    def identity_key(copy)
      [ copy.pay_period_id, copy.kind, copy.source_id ]
    end

    def load_standing_entries_page(company, before_id: nil)
      scope = BooksSignedEntry.where(company_id: company.id).standing.order(entry_date: :desc, id: :desc)
      if before_id
        cursor = BooksSignedEntry.where(company_id: company.id).select(:id, :entry_date).find_by(id: before_id)
        return [ [], false ] unless cursor

        scope = scope.where("entry_date < ? OR (entry_date = ? AND id < ?)", cursor.entry_date, cursor.entry_date, cursor.id)
      end

      rows = scope.limit(SIGNED_ENTRIES_PAGE_SIZE + 1).to_a
      [ rows.first(SIGNED_ENTRIES_PAGE_SIZE), rows.size > SIGNED_ENTRIES_PAGE_SIZE ]
    end

    def serialize_standing_entries(company:, user:, standing:)
      states = export_states_for(company, standing)
      periods = pay_period_info(company, standing.map(&:pay_period_id))
      names = EntryReview.names(company, standing.select { |copy| copy.kind == "paycheck_reversal" }.map(&:lines))

      # Never reread payroll for entries already marked imported in QuickBooks.
      unimported = standing.reject { |copy| states[copy.id][:export_status] == "imported" }
      changed_ids = user ? payroll_changed_ids(user: user, company: company, copies: unimported) : Set.new
      diagnostics = ExportReader.new(company: company).preflight(standing, periods: periods)

      serialized = standing.map do |copy|
        state = states.fetch(copy.id)
        diag = diagnostics[copy.id] || {}
        signed_entry_json(
          copy,
          periods[copy.pay_period_id],
          state.slice(:journal_number, :export_status, :export_count, :latest_export, :seen_token),
          names,
          prior_revision_exports: state[:prior_revision_exports].map { |item| item.except(:updated_by) },
          payroll_changed: changed_ids.include?(copy.id),
          quickbooks_names: diag[:quickbooks_names] || [],
          missing_name_warnings: diag[:missing_name_warnings] || [],
          online_blockers: diag[:online_blockers] || [],
          desktop_blockers: diag[:desktop_blockers] || []
        )
      end

      [ serialized, periods, names, states ]
    end

    def payroll_changed_ids(user:, company:, copies:)
      changed = Set.new
      return changed if copies.empty?

      service = PaydayEntries.new(user: user, company: company)
      copies.group_by(&:pay_period_id).each do |pay_period_id, period_copies|
        payroll = service.payroll(pay_period_id)
        if !payroll.result.pay_period_id || payroll.result.status == :refused
          period_copies.each { |copy| changed << copy.id }
          next
        end

        resolved = service.resolve(payroll).index_by { |entry| entry.signed&.id }
        period_copies.each do |copy|
          entry = resolved[copy.id]
          changed << copy.id if entry.nil? || entry.payroll_changed? || entry.status != "signed"
        end
      end
      changed
    end

    def verify_live_payroll!(user:, company:, copies:, periods: {})
      service = PaydayEntries.new(user: user, company: company)
      changed = []
      changed_labels = []

      copies.group_by(&:pay_period_id).each do |pay_period_id, period_copies|
        payroll = service.payroll(pay_period_id)
        period_labels = period_copies.map { |copy| payday_label(copy, periods[copy.pay_period_id]) }.uniq.join(", ")
        raise Write::Invalid, "#{period_labels}: #{payroll.result.reason}" unless payroll.result.pay_period_id
        raise Write::Invalid, "#{period_labels}: #{payroll.result.reason}" if payroll.result.status == :refused

        resolved = service.resolve(payroll).index_by { |entry| entry.signed&.id }
        period_copies.each do |copy|
          entry = resolved[copy.id]
          label = payday_label(copy, periods[copy.pay_period_id])
          if entry.nil? || entry.payroll_changed?
            changed << { signed_entry_id: copy.id, pay_period_id: copy.pay_period_id, kind: copy.kind, date: copy.entry_date.iso8601, label: label }
            changed_labels << label
          elsif entry.status != "signed"
            raise Write::Invalid, "#{label}: Only signed entries can go in a QuickBooks file."
          end
        end
      end

      return if changed.empty?

      message = if changed.one?
        "#{changed_labels.first}: #{PaydayEntries::PAYROLL_CHANGED}. Withdraw it and sign the new one."
      else
        "#{PaydayEntries::PAYROLL_CHANGED} for #{changed_labels.uniq.join(', ')}. Withdraw them and sign the new ones."
      end
      raise PayrollChanged.new(message, entries: changed)
    end

    def parse_export_entries(entries:)
      out = {}
      Array(entries).each do |item|
        next unless item.respond_to?(:to_h)

        hash = item.to_h.symbolize_keys
        id = Integer(hash[:signed_entry_id], exception: false)
        next unless id&.positive?

        out[id] = {
          seen_token: hash[:seen_token].to_s.strip.presence,
          confirmed: ActiveModel::Type::Boolean.new.cast(hash[:confirmed]) == true
        }
      end
      out
    end

    def never_arrived_warning(started_by:, started_at:, marked_by:, context: :download)
      time = started_at.is_a?(String) ? Time.iso8601(started_at) : started_at
      date_text = time.in_time_zone("Pacific/Guam").strftime("%b %-d, %Y")
      who_marked = marked_by.presence || "Someone"
      tail = context == :withdraw ? "Check QuickBooks before withdrawing it here." : "Check QuickBooks before you download again."
      "A file was started by #{started_by} on #{date_text}. #{who_marked} said it never arrived. #{tail}"
    end

    def classify_exports!(company:, copies:, periods:, requested:, retry_batch_id:)
      signed_entry_ids = copies.map(&:id)
      copies_by_id = copies.index_by(&:id)
      live_states = export_states_for(company, copies)

      # Recompute and compare seen_token for EVERY requested entry under lock.
      stale = []
      signed_entry_ids.each do |id|
        copy = copies_by_id.fetch(id)
        label = payday_label(copy, periods[copy.pay_period_id])
        state = live_states.fetch(id)
        submitted_token = requested.fetch(id)[:seen_token]
        next if submitted_token.present? && submitted_token == state[:seen_token]

        stale << { id: id, message: stale_token_message(label: label, state: state) }
      end
      if stale.any?
        message = "#{stale.map { |item| item[:message] }.join('; ')}. Reload and review before downloading again."
        raise AlreadyExported.new(message, entries: stale.map { |item| item[:id] }, code: "stale_confirmation")
      end

      if retry_batch_id.present?
        batch = BooksExportBatch.where(company_id: company.id).includes(:batch_entries).find(retry_batch_id)
        in_batch = batch.batch_entries.index_by(&:signed_entry_id)

        signed_entry_ids.index_with do |id|
          copy = copies_by_id.fetch(id)
          label = payday_label(copy, periods[copy.pay_period_id])
          state = live_states.fetch(id)
          original = in_batch[id]
          unless original&.import_status == "refused"
            raise Write::Invalid, "Only entries marked refused in that download can be retried."
          end

          all_rows = state[:sent_rows]
          if all_rows.any? { |row| row.import_status == "imported" }
            raise AlreadyExported.new(
              "#{label} (#{original.journal_number}) is already marked imported in another download, so it can't be retried here. Pick and confirm it from the list above if you still need a new file.",
              entries: [ id ]
            )
          end

          imported_prior = state[:prior_revision_exports].select { |item| item[:import_status] == "imported" }
          if imported_prior.any?
            nums = imported_prior.map { |item| item[:journal_number] }.uniq.join(", ")
            raise AlreadyExported.new(
              "#{label} can't be retried here because earlier version #{nums} is marked imported in QuickBooks. Pick and confirm it from the list above if you still need a new file.",
              entries: [ id ]
            )
          end

          latest = all_rows.last
          if latest && latest.id > original.id
            raise AlreadyExported.new(
              "#{label} (#{original.journal_number}) was already downloaded again by #{latest.export_batch.downloaded_by_name}. Reload to see the latest download.",
              entries: [ id ]
            )
          end

          earlier_unmarked = all_rows.select { |row| row.id < original.id && row.import_status != "refused" }
          if earlier_unmarked.any?
            if earlier_unmarked.any? { |row| row.import_status == "downloaded" }
              raise AlreadyExported.new(
                "#{label} (#{original.journal_number}) had an earlier download that was never marked. Pick and confirm it from the list above after checking QuickBooks.",
                entries: [ id ]
              )
            end

            row = earlier_unmarked.last
            warning = never_arrived_warning(
              started_by: row.export_batch.downloaded_by_name,
              started_at: row.export_batch.created_at,
              marked_by: row.import_status_updated_by_name
            )
            raise AlreadyExported.new(
              "#{label} (#{original.journal_number}): #{warning} Pick and confirm it from the list above.",
              entries: [ id ]
            )
          end

          unmarked_prior = state[:prior_revision_exports].reject { |item| item[:all_refused] }
          if unmarked_prior.any?
            nums = unmarked_prior.map { |item| item[:journal_number] }.uniq.join(", ")
            if unmarked_prior.any? { |item| item[:import_status] == "downloaded" }
              raise AlreadyExported.new(
                "#{label} can't be retried here because earlier version #{nums} had a download that was never marked. Pick and confirm it from the list above after checking QuickBooks.",
                entries: [ id ]
              )
            end

            na = unmarked_prior.find { |item| item[:import_status] == "never_arrived" }
            warning = never_arrived_warning(started_by: na[:by], started_at: na[:at], marked_by: na[:marked_by])
            raise AlreadyExported.new(
              "#{label} can't be retried here because earlier version #{nums} was marked never arrived: #{warning} Pick and confirm it from the list above.",
              entries: [ id ]
            )
          end

          [ true, "retry_refused" ]
        end
      else
        unconfirmed = []

        result = signed_entry_ids.index_with do |id|
          copy = copies_by_id.fetch(id)
          label = payday_label(copy, periods[copy.pay_period_id])
          state = live_states.fetch(id)
          prior_same = state[:sent_rows]
          focus_same = state[:focus_row]
          prior_rev = state[:prior_revision_exports]
          confirmed = requested.fetch(id)[:confirmed]

          if !confirmed && prior_same.any?
            unconfirmed << {
              id: id,
              reason: :same_entry,
              label: label,
              journal_number: focus_same.journal_number,
              by: focus_same.export_batch.downloaded_by_name,
              at: focus_same.export_batch.created_at,
              import_status: focus_same.import_status,
              marked_by: focus_same.import_status_updated_by_name
            }
          elsif !confirmed && prior_rev.any?
            unconfirmed << {
              id: id,
              reason: :prior_revision,
              label: label,
              journal_numbers: prior_rev.map { |item| item[:journal_number] }.uniq,
              all_refused: prior_rev.all? { |item| item[:all_refused] },
              any_imported: prior_rev.any? { |item| item[:import_status] == "imported" },
              never_arrived_item: prior_rev.find { |item| item[:import_status] == "never_arrived" },
              any_unmarked: prior_rev.any? { |item| item[:import_status] == "downloaded" }
            }
          end

          if prior_same.any?
            [ true, "deliberate_re_export" ]
          elsif prior_rev.any?
            [ true, "replaces_exported_revision" ]
          else
            [ false, nil ]
          end
        end

        if unconfirmed.any?
          parts = unconfirmed.map do |item|
            if item[:reason] == :prior_revision
              nums = item[:journal_numbers].join(", ")
              if item[:all_refused]
                "#{item[:label]} has an earlier signed version (#{nums}) that was marked refused by QuickBooks and shouldn't be in QuickBooks — take a quick look before including this version"
              elsif item[:any_imported]
                "#{item[:label]} has an earlier signed version already marked imported in QuickBooks (#{nums}) — delete or reverse #{nums} in QuickBooks first"
              elsif item[:any_unmarked]
                "#{item[:label]} has an earlier signed version (#{nums}) where at least one download was never marked — check QuickBooks and delete or reverse #{nums} if it was imported"
              else
                na = item[:never_arrived_item]
                warning = never_arrived_warning(started_by: na[:by], started_at: na[:at], marked_by: na[:marked_by])
                "#{item[:label]} has an earlier signed version (#{nums}): #{warning}"
              end
            elsif item[:import_status] == "never_arrived"
              warning = never_arrived_warning(started_by: item[:by], started_at: item[:at], marked_by: item[:marked_by])
              "#{item[:label]} (#{item[:journal_number]}): #{warning}"
            else
              "#{item[:label]} (#{item[:journal_number]}, downloaded by #{item[:by]}) is already in a file"
            end
          end
          message = "#{parts.join('; ')}. Confirm each repeat entry to include it again."
          raise AlreadyExported.new(message, entries: unconfirmed.map { |item| item[:id] })
        end

        result
      end
    end

    def stale_token_message(label:, state:)
      sent_rows = state[:sent_rows]
      focus_row = state[:focus_row]
      imported_row = sent_rows.find { |row| row.import_status == "imported" }
      imported_prior = state[:prior_revision_exports].find { |item| item[:import_status] == "imported" }

      if imported_row
        who = imported_row.import_status_updated_by_name
        "#{label} (#{imported_row.journal_number}) is now marked imported#{who ? " by #{who}" : ''} since you loaded this page"
      elsif imported_prior
        who = imported_prior[:updated_by]
        "#{label}: earlier version #{imported_prior[:journal_number]} is now marked imported#{who ? " by #{who}" : ''} since you loaded this page"
      elsif focus_row
        if focus_row.import_status == "refused"
          who = focus_row.import_status_updated_by_name
          "#{label} (#{focus_row.journal_number}) was marked refused#{who ? " by #{who}" : ''} since you loaded this page"
        elsif focus_row.import_status == "never_arrived"
          warning = never_arrived_warning(
            started_by: focus_row.export_batch.downloaded_by_name,
            started_at: focus_row.export_batch.created_at,
            marked_by: focus_row.import_status_updated_by_name
          )
          "#{label} (#{focus_row.journal_number}): #{warning}"
        else
          "#{label} (#{focus_row.journal_number}) was downloaded by #{focus_row.export_batch.downloaded_by_name} since you loaded this page"
        end
      elsif state[:prior_revision_exports].any?
        nums = state[:prior_revision_exports].map { |item| item[:journal_number] }.uniq.join(", ")
        "#{label}: earlier version #{nums} changed status since you loaded this page"
      else
        "#{label} changed download status since you loaded this page"
      end
    end

    def assign_journal_numbers!(company, signed_entry_ids)
      existing = BooksJournalNumber.where(company_id: company.id, signed_entry_id: signed_entry_ids)
        .pluck(:signed_entry_id, :journal_number).to_h

      missing = signed_entry_ids - existing.keys
      return existing if missing.empty?

      next_seq = BooksJournalNumber.where(company_id: company.id).maximum(:sequence_number).to_i
      missing.each do |id|
        next_seq += 1
        number = BooksJournalNumber.format_sequence(next_seq)
        BooksJournalNumber.create!(company: company, signed_entry_id: id, sequence_number: next_seq, journal_number: number)
        existing[id] = number
      end
      existing
    end

    def save_edition_under_lock!(actor, company, switch, edition, audit_if_unchanged: true)
      setting = BooksExportSetting.find_or_initialize_by(company_id: company.id)
      changed = setting.new_record? || setting.edition != edition
      return setting if !changed && !audit_if_unchanged

      before_edition = setting.edition_was
      setting.assign_attributes(edition: edition, updated_by: actor)
      setting.save!
      Write.audit!(actor, company, switch, "books_export_setting#update", setting,
        subject: edition_label(edition), before_values: { edition: before_edition }.compact, after_values: { edition: edition }) if changed
      setting
    end

    def load_batches_page(company, before_id: nil, known_periods: {}, known_names: {}, known_standing_ids: [], known_states: {})
      scope = BooksExportBatch.where(company_id: company.id).includes(:batch_entries).order(id: :desc)
      scope = scope.where("id < ?", before_id) if before_id
      rows = scope.limit(RECENT_BATCHES_LIMIT + 1).to_a
      has_more = rows.size > RECENT_BATCHES_LIMIT
      recent_batches = rows.first(RECENT_BATCHES_LIMIT)

      batch_signed_ids = recent_batches.flat_map { |batch| batch.batch_entries.map(&:signed_entry_id) }.uniq
      batch_copies = BooksSignedEntry.where(company_id: company.id, id: batch_signed_ids).includes(:event).index_by(&:id)
      missing_periods = batch_copies.values.map(&:pay_period_id) - known_periods.keys
      batch_periods = known_periods.merge(pay_period_info(company, missing_periods))
      extra_reversals = batch_copies.values.select { |copy| copy.kind == "paycheck_reversal" && !known_standing_ids.include?(copy.id) }
      batch_names = known_names.merge(EntryReview.names(company, extra_reversals.map(&:lines)))
      missing_state_copies = batch_copies.values.reject { |copy| known_states.key?(copy.id) }
      batch_states = known_states.merge(export_states_for(company, missing_state_copies))

      serialized = recent_batches.map do |batch|
        batch_json(batch, batch_copies, batch_periods, batch_names, batch_states)
      end
      [ serialized, has_more ]
    end

    def serialize_single_batch(company, batch)
      signed_ids = batch.batch_entries.map(&:signed_entry_id).uniq
      copies = BooksSignedEntry.where(company_id: company.id, id: signed_ids).includes(:event).index_by(&:id)
      periods = pay_period_info(company, copies.values.map(&:pay_period_id))
      names = EntryReview.names(company, copies.values.select { |copy| copy.kind == "paycheck_reversal" }.map(&:lines))
      states = export_states_for(company, copies.values)
      batch_json(batch, copies, periods, names, states)
    end

    def edition_label(edition)
      edition == "quickbooks_desktop" ? "QuickBooks Desktop (IIF)" : "QuickBooks Online (CSV)"
    end

    def payday_label(copy, period)
      raw_pay_date = period&.dig(:pay_date)
      pay_date = raw_pay_date.is_a?(String) ? Date.iso8601(raw_pay_date) : (raw_pay_date || copy.entry_date)
      date_text = pay_date.strftime("%b %-d, %Y")
      run_type = period&.dig(:run_type)
      base = run_type ? "#{date_text} payday (#{run_type.capitalize})" : "#{date_text} payday"
      case copy.kind
      when "payroll_void" then "Void of #{base}"
      when "paycheck_reversal" then "Void of paycheck (#{base})"
      else base
      end
    end

    def pay_period_info(company, pay_period_ids)
      ids = Array(pay_period_ids).compact.uniq
      return {} if ids.empty?

      PayPeriod.where(company_id: company.id, id: ids)
        .pluck(:id, :pay_date, :start_date, :end_date, :run_purpose, :correction_status)
        .to_h do |id, pay_date, start_date, end_date, purpose, correction|
          [ id, {
            pay_date: pay_date&.iso8601, start_date: start_date&.iso8601, end_date: end_date&.iso8601,
            run_type: PaydayList.run_type(purpose, correction)
          } ]
        end
    end

    def signed_entry_json(copy, period, export_summary, names, prior_revision_exports: [], payroll_changed: false, quickbooks_names: [], missing_name_warnings: [], online_blockers: [], desktop_blockers: [])
      {
        id: copy.id,
        pay_period_id: copy.pay_period_id,
        pay_date: period&.dig(:pay_date) || copy.entry_date.iso8601,
        start_date: period&.dig(:start_date),
        end_date: period&.dig(:end_date),
        run_type: period&.dig(:run_type),
        kind: copy.kind,
        source_id: copy.source_id,
        date: copy.entry_date.iso8601,
        debit_cents: copy.debit_cents,
        credit_cents: copy.credit_cents,
        signed_by: copy.signed_by_name,
        signed_at: copy.created_at.iso8601,
        person: EntryReview.voided_person(copy.kind, copy.lines, names),
        payroll_changed: payroll_changed,
        prior_revision_exports: prior_revision_exports,
        quickbooks_names: quickbooks_names,
        missing_name_warnings: missing_name_warnings,
        online_blockers: online_blockers,
        desktop_blockers: desktop_blockers
      }.merge(export_summary)
    end

    def batch_json(batch, copies, periods, names, states)
      entries = batch.batch_entries.sort_by { |row| [ row.part_index, row.id ] }.map do |row|
        copy = copies[row.signed_entry_id]
        period = copy && periods[copy.pay_period_id]
        state = states[row.signed_entry_id]
        sent_rows = state ? state[:sent_rows] : []
        latest_sent_id = sent_rows.last&.id
        any_imported = state ? (state[:export_status] == "imported") : false
        prior_imported = state ? state[:prior_revision_exports].any? { |item| item[:import_status] == "imported" } : false
        other_unmarked = sent_rows.any? { |other| other.id != row.id && other.import_status != "refused" }
        prior_unmarked = state ? state[:prior_revision_exports].any? { |item| !item[:all_refused] } : false
        {
          id: row.id,
          signed_entry_id: row.signed_entry_id,
          pay_period_id: copy&.pay_period_id,
          pay_date: period&.dig(:pay_date) || copy&.entry_date&.iso8601,
          run_type: period&.dig(:run_type),
          kind: copy&.kind,
          source_id: copy&.source_id,
          date: copy&.entry_date&.iso8601,
          person: (EntryReview.voided_person(copy.kind, copy.lines, names) if copy),
          withdrawn: copy&.withdrawn? || false,
          journal_number: row.journal_number,
          part_index: row.part_index,
          row_count: row.row_count,
          debit_cents: row.debit_cents,
          credit_cents: row.credit_cents,
          re_export: row.re_export,
          re_export_reason: row.re_export_reason,
          import_status: row.import_status,
          import_note: row.import_note,
          import_status_updated_by: row.import_status_updated_by_name,
          import_status_updated_at: row.import_status_updated_at&.iso8601,
          seen_token: state&.dig(:seen_token),
          can_retry: row.import_status == "refused" &&
            latest_sent_id == row.id &&
            !(copy&.withdrawn?) &&
            !any_imported &&
            !prior_imported &&
            !other_unmarked &&
            !prior_unmarked
        }
      end

      {
        id: batch.id,
        edition: batch.edition,
        filename: batch.filename,
        file_count: batch.file_count,
        row_count: batch.row_count,
        entry_count: batch.entry_count,
        debit_cents: batch.debit_cents,
        credit_cents: batch.credit_cents,
        file_fingerprint: batch.file_fingerprint,
        file_fingerprints: batch.file_fingerprints,
        downloaded_by: batch.downloaded_by_name,
        downloaded_at: batch.created_at.iso8601,
        entries: entries
      }
    end
  end
end
