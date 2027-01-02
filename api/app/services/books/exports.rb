# frozen_string_literal: true

module Books
  # Coordinates QuickBooks file exports: remembers each client's edition,
  # verifies live payroll before exporting stored signed lines, assigns stable
  # per-client journal numbers, prevents concurrent double-downloads as new,
  # records every download and tracks per-entry import outcomes.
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

    def index(company:)
      setting = BooksExportSetting.find_by(company_id: company.id)
      edition = setting&.edition || BooksExportSetting::DEFAULT_EDITION

      standing = BooksSignedEntry.where(company_id: company.id).standing.order(entry_date: :desc, id: :desc).to_a
      standing_ids = standing.map(&:id)
      summaries = summary_for(company, standing_ids)
      periods = pay_period_info(company, standing.map(&:pay_period_id))
      names = EntryReview.names(company, standing.select { |copy| copy.kind == "paycheck_reversal" }.map(&:lines))

      recent_batches = BooksExportBatch.where(company_id: company.id)
        .includes(:batch_entries)
        .order(created_at: :desc, id: :desc)
        .limit(RECENT_BATCHES_LIMIT)
        .to_a

      batch_signed_ids = recent_batches.flat_map { |batch| batch.batch_entries.map(&:signed_entry_id) }.uniq
      batch_copies = BooksSignedEntry.where(company_id: company.id, id: batch_signed_ids).includes(:event).index_by(&:id)
      batch_periods = periods.merge(pay_period_info(company, batch_copies.values.map(&:pay_period_id) - periods.keys))
      batch_names = names.merge(EntryReview.names(company, batch_copies.values.select { |copy| copy.kind == "paycheck_reversal" && !standing_ids.include?(copy.id) }.map(&:lines)))
      latest_entry_ids = BooksExportBatchEntry.where(company_id: company.id, signed_entry_id: batch_signed_ids)
        .group(:signed_entry_id).maximum(:id)

      {
        edition: edition,
        can_export: !Current.impersonated_session?,
        signed_entries: standing.map { |copy| signed_entry_json(copy, periods[copy.pay_period_id], summaries[copy.id], names) },
        batches: recent_batches.map { |batch| batch_json(batch, batch_copies, batch_periods, batch_names, latest_entry_ids) }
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

    def export!(user:, company:, edition:, signed_entry_ids:, include_already_exported: false, retry_batch_id: nil)
      edition = edition.to_s
      raise Write::Invalid, "Choose QuickBooks Online or QuickBooks Desktop." unless BooksExportSetting::EDITIONS.include?(edition)

      ids = Array(signed_entry_ids).map { |value| Integer(value, exception: false) }.compact.uniq
      raise Write::Invalid, "Choose at least one signed entry to download." if ids.empty?
      raise Write::Invalid, "Choose at most #{MAX_ENTRIES_PER_EXPORT} entries at a time." if ids.size > MAX_ENTRIES_PER_EXPORT

      copies = BooksSignedEntry.where(company_id: company.id, id: ids).includes(:event).to_a
      if copies.size != ids.size
        raise ActiveRecord::RecordNotFound, "One of those signed entries could not be found."
      end
      if copies.any?(&:withdrawn?)
        raise Write::Invalid, "A withdrawn entry can't be put in a QuickBooks file. Choose current signed entries only."
      end

      # Re-read payroll fresh BEFORE taking Books::Write lock (never read payroll inside the lock).
      verify_live_payroll!(user:, company:, copies:)

      reader = ExportReader.new(company: company)
      export_entries = reader.read(copies)
      ordered_ids = export_entries.map(&:signed_entry_id)

      Write.call(user: user, company: company) do |actor, locked, switch|
        fresh_copies = BooksSignedEntry.where(company_id: locked.id, id: ordered_ids).includes(:event).index_by(&:id)
        if fresh_copies.size != ordered_ids.size || fresh_copies.values.any?(&:withdrawn?)
          raise Write::Conflict, "One of these entries was withdrawn while the file was being prepared. Reload and try again."
        end

        re_export_map = classify_exports!(
          company: locked, signed_entry_ids: ordered_ids,
          include_already_exported: include_already_exported, retry_batch_id: retry_batch_id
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
    end

    def update_import_status!(user:, company:, batch_id:, entries:)
      updates = Array(entries)
      raise Write::Invalid, "Choose at least one entry to update." if updates.empty?

      parsed = updates.map do |item|
        hash = item.to_h.symbolize_keys
        signed_entry_id = Integer(hash[:signed_entry_id], exception: false)
        status = hash[:status].to_s
        note = hash[:note].to_s.delete("\0").strip.presence
        raise Write::Invalid, "Each entry must be marked imported or refused." unless signed_entry_id && %w[imported refused].include?(status)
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

          row.update!(
            import_status: update[:status],
            import_note: update[:note],
            import_status_updated_by: actor,
            import_status_updated_by_name: actor.name,
            import_status_updated_at: now
          )
          changed_numbers << { journal_number: row.journal_number, status: row.import_status }
        end

        Write.audit!(actor, locked, switch, "books_export_batch#import_status", batch,
          subject: "QuickBooks import status for #{batch.filename}",
          edition: batch.edition, updates: changed_numbers)

        batch.reload
        copies = BooksSignedEntry.where(company_id: locked.id, id: batch.batch_entries.map(&:signed_entry_id)).includes(:event).index_by(&:id)
        periods = pay_period_info(locked, copies.values.map(&:pay_period_id))
        names = EntryReview.names(locked, copies.values.select { |copy| copy.kind == "paycheck_reversal" }.map(&:lines))
        latest_ids = BooksExportBatchEntry.where(company_id: locked.id, signed_entry_id: copies.keys).group(:signed_entry_id).maximum(:id)
        { batch: batch_json(batch, copies, periods, names, latest_ids) }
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

    def verify_live_payroll!(user:, company:, copies:)
      service = PaydayEntries.new(user: user, company: company)
      changed = []

      copies.group_by(&:pay_period_id).each do |pay_period_id, period_copies|
        payroll = service.payroll(pay_period_id)
        raise Write::Invalid, payroll.result.reason unless payroll.result.pay_period_id
        raise Write::Invalid, payroll.result.reason if payroll.result.status == :refused

        resolved = service.resolve(payroll).index_by { |entry| entry.signed&.id }
        period_copies.each do |copy|
          entry = resolved[copy.id]
          if entry.nil? || entry.payroll_changed?
            changed << { signed_entry_id: copy.id, pay_period_id: copy.pay_period_id, kind: copy.kind, date: copy.entry_date.iso8601 }
          elsif entry.status != "signed"
            raise Write::Invalid, "Only signed entries can go in a QuickBooks file."
          end
        end
      end

      return if changed.empty?

      raise PayrollChanged.new("#{PaydayEntries::PAYROLL_CHANGED}. Withdraw it and sign the new one.", entries: changed)
    end

    def classify_exports!(company:, signed_entry_ids:, include_already_exported:, retry_batch_id:)
      existing_by_entry = BooksExportBatchEntry.where(company_id: company.id, signed_entry_id: signed_entry_ids)
        .includes(:export_batch)
        .order(:id)
        .group_by(&:signed_entry_id)

      if retry_batch_id.present?
        batch = BooksExportBatch.where(company_id: company.id).includes(:batch_entries).find(retry_batch_id)
        in_batch = batch.batch_entries.index_by(&:signed_entry_id)

        signed_entry_ids.index_with do |id|
          original = in_batch[id]
          unless original&.import_status == "refused"
            raise Write::Invalid, "Only entries marked refused in that download can be retried."
          end

          latest = existing_by_entry.fetch(id, []).last
          if latest && latest.id > original.id
            raise AlreadyExported.new(
              "#{original.journal_number} was already downloaded again by #{latest.export_batch.downloaded_by_name}. Reload to see the latest download.",
              entries: [ id ]
            )
          end
          [ true, "retry_refused" ]
        end
      else
        already = []
        result = signed_entry_ids.index_with do |id|
          prior = existing_by_entry[id] || []
          if prior.any?
            already << prior.last
            [ true, "deliberate_re_export" ]
          else
            [ false, nil ]
          end
        end

        if already.any? && !include_already_exported
          first = already.first
          who = first.export_batch.downloaded_by_name
          message = if already.one?
            "Entry #{first.journal_number} is already in a file downloaded by #{who}. Choose to include entries already in a file if you want it again."
          else
            "#{already.size} selected entries are already in a file (including #{first.journal_number}, downloaded by #{who}). Choose to include entries already in a file if you want them again."
          end
          raise AlreadyExported.new(message, entries: already.map(&:signed_entry_id))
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

    def edition_label(edition)
      edition == "quickbooks_desktop" ? "QuickBooks Desktop (IIF)" : "QuickBooks Online (CSV)"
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

    def signed_entry_json(copy, period, export_summary, names)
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
        person: EntryReview.voided_person(copy.kind, copy.lines, names)
      }.merge(export_summary)
    end

    def batch_json(batch, copies, periods, names, latest_entry_ids)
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
          can_retry: row.import_status == "refused" && latest_entry_ids[row.signed_entry_id] == row.id && !(copy&.withdrawn?)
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
