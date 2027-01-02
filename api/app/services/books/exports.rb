# frozen_string_literal: true

module Books
  # Coordinates QuickBooks file exports: remembers each client's edition,
  # verifies live payroll before and after writing, assigns stable per-client
  # journal numbers, prevents concurrent double-downloads as new, tracks prior
  # exported revisions across withdraw/re-sign cycles, records every download,
  # and tracks per-entry import outcomes.
  module Exports
    MAX_ENTRIES_PER_EXPORT = 50
    RECENT_BATCHES_LIMIT = 25

    class AlreadyExported < Write::Conflict
      attr_reader :entries

      def initialize(message, entries: [])
        @entries = entries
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

    def index(company:, user: nil, before_batch_id: nil)
      if before_batch_id.present?
        cursor = Integer(before_batch_id, exception: false)
        raise Write::Invalid, "Invalid download cursor." unless cursor&.positive?

        page, has_more = load_batches_page(company, before_id: cursor)
        return { batches: page, has_more_batches: has_more }
      end

      setting = BooksExportSetting.find_by(company_id: company.id)
      edition = setting&.edition || BooksExportSetting::DEFAULT_EDITION

      standing = BooksSignedEntry.where(company_id: company.id).standing.order(entry_date: :desc, id: :desc).to_a
      standing_ids = standing.map(&:id)
      summaries = summary_for(company, standing_ids)
      periods = pay_period_info(company, standing.map(&:pay_period_id))
      names = EntryReview.names(company, standing.select { |copy| copy.kind == "paycheck_reversal" }.map(&:lines))
      prior_revisions = prior_revision_exports_for(company, standing)
      changed_ids = user ? payroll_changed_ids(user: user, company: company, copies: standing) : Set.new
      diagnostics = ExportReader.new(company: company).preflight(standing)

      batches, has_more = load_batches_page(company, known_periods: periods, known_names: names, known_standing_ids: standing_ids)

      {
        edition: edition,
        can_export: !Current.impersonated_session?,
        max_entries_per_export: MAX_ENTRIES_PER_EXPORT,
        signed_entries: standing.map do |copy|
          diag = diagnostics[copy.id] || {}
          signed_entry_json(
            copy,
            periods[copy.pay_period_id],
            summaries[copy.id],
            names,
            prior_revision_exports: prior_revisions.fetch(identity_key(copy), []),
            payroll_changed: changed_ids.include?(copy.id),
            missing_name_warnings: diag[:missing_name_warnings] || [],
            desktop_blockers: diag[:desktop_blockers] || []
          )
        end,
        batches: batches,
        has_more_batches: has_more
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

    def export!(user:, company:, edition:, signed_entry_ids:, confirmed_repeat_entry_ids: [], retry_batch_id: nil)
      edition = edition.to_s
      raise Write::Invalid, "Choose QuickBooks Online or QuickBooks Desktop." unless BooksExportSetting::EDITIONS.include?(edition)

      ids = Array(signed_entry_ids).map { |value| Integer(value, exception: false) }.compact.uniq
      raise Write::Invalid, "Choose at least one signed entry to download." if ids.empty?
      raise Write::Invalid, "Choose at most #{MAX_ENTRIES_PER_EXPORT} entries at a time." if ids.size > MAX_ENTRIES_PER_EXPORT

      confirmed_ids = Set.new(Array(confirmed_repeat_entry_ids).filter_map { |value| Integer(value, exception: false) })

      copies = BooksSignedEntry.where(company_id: company.id, id: ids).includes(:event).to_a
      if copies.size != ids.size
        raise ActiveRecord::RecordNotFound, "One of those signed entries could not be found."
      end
      if copies.any?(&:withdrawn?)
        raise Write::Invalid, "A withdrawn entry can't be put in a QuickBooks file. Choose current signed entries only."
      end

      periods = pay_period_info(company, copies.map(&:pay_period_id))

      # Re-read payroll fresh BEFORE taking Books::Write lock (never read payroll inside the lock).
      verify_live_payroll!(user:, company:, copies:, periods:)

      reader = ExportReader.new(company: company)
      export_entries = reader.read(copies)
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
          confirmed_repeat_ids: confirmed_ids,
          retry_batch_id: retry_batch_id
        )
        journal_numbers = assign_journal_numbers!(locked, ordered_ids)

        numbered_entries = export_entries.map { |entry| entry.with(journal_number: journal_numbers.fetch(entry.signed_entry_id)) }
        writer = edition == "quickbooks_desktop" ? QuickbooksDesktopIif : QuickbooksOnlineCsv
        result = writer.write(numbered_entries)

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

      # Re-read payroll after the write (just like SignOff.sign!). If payroll
      # committed a change while this waited for the lock, mark the unsent
      # batch entries refused and return no file, naming the payday.
      begin
        verify_live_payroll!(user:, company:, copies:, periods:)
      rescue PayrollChanged
        mark_unsent_due_to_payroll_change!(user: user, company: company, batch_id: download.batch.id)
        raise
      end

      download
    end

    def update_import_status!(user:, company:, batch_id:, entries: [], mark_waiting_imported: false, change_refused: false)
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
        unless signed_entry_id && BooksExportBatchEntry::IMPORT_STATUSES.include?(status)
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
          if row.import_status == "refused" && update[:status] != "refused" && !change_refused
            raise Write::Invalid, "Refused entries can only be changed from the per-entry import results dialog."
          end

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
          changed_numbers << { journal_number: row.journal_number, status: row.import_status }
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

    def mark_unsent_due_to_payroll_change!(user:, company:, batch_id:)
      Write.call(user: user, company: company) do |actor, locked, switch|
        batch = BooksExportBatch.where(company_id: locked.id).includes(:batch_entries).find(batch_id)
        now = Time.current
        batch.batch_entries.each do |row|
          row.update!(
            import_status: "refused",
            import_note: "No file sent: payroll changed while preparing the file.",
            import_status_updated_by: actor,
            import_status_updated_by_name: actor.name,
            import_status_updated_at: now
          )
        end
        Write.audit!(actor, locked, switch, "books_export_batch#aborted_payroll_changed", batch,
          subject: "Aborted #{batch.filename} after payroll changed", edition: batch.edition)
      end
    end

    # Bounded export summary for a set of signed_entry_ids (2 queries total).
    def summary_for(company, signed_entry_ids)
      ids = Array(signed_entry_ids).compact.uniq
      return {} if ids.empty?

      numbers = BooksJournalNumber.where(company_id: company.id, signed_entry_id: ids).pluck(:signed_entry_id, :journal_number).to_h
      rows_by_entry = BooksExportBatchEntry.where(company_id: company.id, signed_entry_id: ids)
        .includes(:export_batch)
        .order(:id)
        .group_by(&:signed_entry_id)

      ids.index_with do |id|
        rows = rows_by_entry[id] || []
        latest = rows.last
        status = if rows.empty?
          "not_exported"
        elsif rows.any? { |row| row.import_status == "imported" }
          "imported"
        else
          latest.import_status
        end

        {
          journal_number: numbers[id],
          export_status: status,
          export_count: rows.size,
          latest_export: latest && {
            batch_id: latest.export_batch_id,
            edition: latest.export_batch.edition,
            by: latest.export_batch.downloaded_by_name,
            at: latest.export_batch.created_at.iso8601,
            import_status: latest.import_status,
            import_note: latest.import_note,
            import_status_updated_by: latest.import_status_updated_by_name,
            import_status_updated_at: latest.import_status_updated_at&.iso8601,
            re_export: latest.re_export
          }
        }
      end
    end

    # Bounded lookup of earlier signed revisions of the same (pay_period_id,
    # kind, source_id) that were ever put in a QuickBooks file.
    def prior_revision_exports_for(company, copies)
      return {} if copies.empty?

      current_ids = copies.map(&:id)
      identities = copies.map { |copy| identity_key(copy) }.uniq
      period_ids = copies.map(&:pay_period_id).uniq

      siblings = BooksSignedEntry.where(company_id: company.id, pay_period_id: period_ids)
        .where.not(id: current_ids)
        .select(:id, :pay_period_id, :kind, :source_id)
        .select { |sibling| identities.include?(identity_key(sibling)) }
      return {} if siblings.empty?

      sibling_ids = siblings.map(&:id)
      rows_by_sibling = BooksExportBatchEntry.where(company_id: company.id, signed_entry_id: sibling_ids)
        .includes(:export_batch)
        .order(:id)
        .group_by(&:signed_entry_id)

      by_identity = Hash.new { |hash, key| hash[key] = [] }
      siblings.each do |sibling|
        rows = rows_by_sibling[sibling.id]
        next if rows.blank?

        latest = rows.last
        status = rows.any? { |row| row.import_status == "imported" } ? "imported" : latest.import_status
        by_identity[identity_key(sibling)] << {
          signed_entry_id: sibling.id,
          journal_number: latest.journal_number,
          import_status: status,
          by: latest.export_batch.downloaded_by_name,
          at: latest.export_batch.created_at.iso8601
        }
      end
      by_identity.each_value { |list| list.sort_by! { |item| item[:at] }.reverse! }
      by_identity
    end

    def identity_key(copy)
      [ copy.pay_period_id, copy.kind, copy.source_id ]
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
        raise Write::Invalid, payroll.result.reason unless payroll.result.pay_period_id
        raise Write::Invalid, payroll.result.reason if payroll.result.status == :refused

        resolved = service.resolve(payroll).index_by { |entry| entry.signed&.id }
        period_copies.each do |copy|
          entry = resolved[copy.id]
          if entry.nil? || entry.payroll_changed?
            label = payday_label(copy, periods[copy.pay_period_id])
            changed << { signed_entry_id: copy.id, pay_period_id: copy.pay_period_id, kind: copy.kind, date: copy.entry_date.iso8601, label: label }
            changed_labels << label
          elsif entry.status != "signed"
            raise Write::Invalid, "Only signed entries can go in a QuickBooks file."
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

    def classify_exports!(company:, copies:, periods:, confirmed_repeat_ids:, retry_batch_id:)
      signed_entry_ids = copies.map(&:id)
      copies_by_id = copies.index_by(&:id)
      existing_by_entry = BooksExportBatchEntry.where(company_id: company.id, signed_entry_id: signed_entry_ids)
        .includes(:export_batch)
        .order(:id)
        .group_by(&:signed_entry_id)
      prior_revisions = prior_revision_exports_for(company, copies)

      if retry_batch_id.present?
        batch = BooksExportBatch.where(company_id: company.id).includes(:batch_entries).find(retry_batch_id)
        in_batch = batch.batch_entries.index_by(&:signed_entry_id)

        signed_entry_ids.index_with do |id|
          copy = copies_by_id.fetch(id)
          label = payday_label(copy, periods[copy.pay_period_id])
          original = in_batch[id]
          unless original&.import_status == "refused"
            raise Write::Invalid, "Only entries marked refused in that download can be retried."
          end

          all_rows = existing_by_entry.fetch(id, [])
          if all_rows.any? { |row| row.import_status == "imported" }
            raise AlreadyExported.new(
              "#{label} (#{original.journal_number}) is already marked imported in another download, so it can't be retried here.",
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
          [ true, "retry_refused" ]
        end
      else
        unconfirmed = []
        result = signed_entry_ids.index_with do |id|
          copy = copies_by_id.fetch(id)
          prior_same = existing_by_entry[id] || []
          prior_rev = prior_revisions.fetch(identity_key(copy), [])

          if prior_same.any?
            unless confirmed_repeat_ids.include?(id)
              last_row = prior_same.last
              unconfirmed << {
                id: id,
                reason: :same_entry,
                label: payday_label(copy, periods[copy.pay_period_id]),
                journal_number: last_row.journal_number,
                by: last_row.export_batch.downloaded_by_name
              }
            end
            [ true, "deliberate_re_export" ]
          elsif prior_rev.any?
            unless confirmed_repeat_ids.include?(id)
              unconfirmed << {
                id: id,
                reason: :prior_revision,
                label: payday_label(copy, periods[copy.pay_period_id]),
                journal_numbers: prior_rev.map { |item| item[:journal_number] }.uniq
              }
            end
            [ true, "replaces_exported_revision" ]
          else
            [ false, nil ]
          end
        end

        if unconfirmed.any?
          parts = unconfirmed.map do |item|
            if item[:reason] == :prior_revision
              nums = item[:journal_numbers].join(", ")
              "#{item[:label]} has an earlier signed version already in a QuickBooks file (#{nums}) — delete or reverse #{nums} in QuickBooks first"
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

    def load_batches_page(company, before_id: nil, known_periods: {}, known_names: {}, known_standing_ids: [])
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
      latest_entry_ids = BooksExportBatchEntry.where(company_id: company.id, signed_entry_id: batch_signed_ids)
        .group(:signed_entry_id).maximum(:id)
      imported_entry_ids = BooksExportBatchEntry.where(company_id: company.id, signed_entry_id: batch_signed_ids, import_status: "imported")
        .distinct.pluck(:signed_entry_id).to_set

      serialized = recent_batches.map do |batch|
        batch_json(batch, batch_copies, batch_periods, batch_names, latest_entry_ids, imported_entry_ids)
      end
      [ serialized, has_more ]
    end

    def serialize_single_batch(company, batch)
      signed_ids = batch.batch_entries.map(&:signed_entry_id).uniq
      copies = BooksSignedEntry.where(company_id: company.id, id: signed_ids).includes(:event).index_by(&:id)
      periods = pay_period_info(company, copies.values.map(&:pay_period_id))
      names = EntryReview.names(company, copies.values.select { |copy| copy.kind == "paycheck_reversal" }.map(&:lines))
      latest_ids = BooksExportBatchEntry.where(company_id: company.id, signed_entry_id: signed_ids).group(:signed_entry_id).maximum(:id)
      imported_ids = BooksExportBatchEntry.where(company_id: company.id, signed_entry_id: signed_ids, import_status: "imported")
        .distinct.pluck(:signed_entry_id).to_set
      batch_json(batch, copies, periods, names, latest_ids, imported_ids)
    end

    def edition_label(edition)
      edition == "quickbooks_desktop" ? "QuickBooks Desktop (IIF)" : "QuickBooks Online (CSV)"
    end

    def payday_label(copy, period)
      pay_date = period&.dig(:pay_date) ? Date.iso8601(period[:pay_date]) : copy.entry_date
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

    def signed_entry_json(copy, period, export_summary, names, prior_revision_exports: [], payroll_changed: false, missing_name_warnings: [], desktop_blockers: [])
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
        missing_name_warnings: missing_name_warnings,
        desktop_blockers: desktop_blockers
      }.merge(export_summary)
    end

    def batch_json(batch, copies, periods, names, latest_entry_ids, imported_entry_ids)
      entries = batch.batch_entries.sort_by { |row| [ row.part_index, row.id ] }.map do |row|
        copy = copies[row.signed_entry_id]
        period = copy && periods[copy.pay_period_id]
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
          can_retry: row.import_status == "refused" &&
            latest_entry_ids[row.signed_entry_id] == row.id &&
            !(copy&.withdrawn?) &&
            !imported_entry_ids.include?(row.signed_entry_id)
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
