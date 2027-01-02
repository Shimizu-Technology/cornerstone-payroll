# frozen_string_literal: true

module Books
  # A person signs a ready entry, or withdraws one that was signed.
  module SignOff
    CHANGED = "This entry changed since you opened it. Reload and check it again."

    class ImportedWarning < Write::Conflict
      attr_reader :journal_number, :code, :export_status

      def initialize(message, journal_number: nil, code: "imported_in_quickbooks", export_status: "imported")
        @journal_number = journal_number
        @code = code
        @export_status = export_status
        super(message)
      end
    end

    module_function

    # fingerprint: the one shown with the entry the person checked.
    #
    # Payroll is read before the lock and its pay period is never locked, so a
    # correction can commit while this waits. Reading payroll again after the
    # save finds it, and the entry returned says payroll changed. A correction
    # after that shows the next time the entry is opened.
    #
    # Part C must check the same way: read payroll again and export only an
    # entry whose status is "signed". Entry#payroll_changed? covers changed
    # lines and a register, liability or loan tie-out that no longer matches.
    def sign!(user:, company:, pay_period_id:, kind:, source_id:, fingerprint:)
      entries = PaydayEntries.new(user: user, company: company)
      payroll = entries.payroll(pay_period_id)
      raise ActiveRecord::RecordNotFound unless payroll.result.pay_period_id
      raise Write::Invalid, payroll.result.reason if payroll.result.status == :refused

      signed = Write.call(user: user, company: company) do |actor, locked, switch|
        entry = entries.resolve(payroll).find { |row| row.kind == kind.to_s && row.source_id.to_s == source_id.to_s }
        raise Write::Conflict, CHANGED unless entry
        raise Write::Conflict, signed_message(entry) if entry.signed
        raise Write::Conflict, CHANGED unless entry.fingerprint == fingerprint.to_s
        raise Write::Invalid, entry.missing.pluck(:message).first(3).join(" ") unless entry.status == "ready"

        scope = BooksSignedEntry.where(company_id: locked.id, pay_period_id: payroll.result.pay_period_id, kind: entry.kind, source_id: entry.source_id)
        copy = BooksSignedEntry.create!(company: locked, pay_period_id: payroll.result.pay_period_id, kind: entry.kind, source_id: entry.source_id,
          revision: scope.maximum(:revision).to_i + 1, entry_date: entry.date, lines: entry.lines, debit_cents: entry.debit_cents,
          credit_cents: entry.credit_cents, fingerprint: entry.fingerprint, payroll_fingerprint: entry.payroll_fingerprint,
          signed_by: actor, signed_by_name: actor.name)
        audit!(actor, locked, switch, "books_signed_entry#sign", copy)
        copy
      end
      PaydayEntries.new(user: user, company: company).current(signed)
    end

    def withdraw!(user:, company:, id:, reason:, acknowledge_imported: false, acknowledge_exported: false, seen_token: nil)
      reason = reason.to_s.delete("\0").strip
      raise Write::Invalid, "Enter a reason of up to 500 characters." unless reason.length.between?(1, 500)

      Write.call(user: user, company: company) do |actor, locked, switch|
        copy = BooksSignedEntry.where(company_id: locked.id).includes(:event).find(id)
        raise Write::Conflict, "This entry was already #{copy.event.event_type}, so it can't be withdrawn." if copy.event
        if copy.kind == "payday" && BooksSignedEntry.where(company_id: locked.id, pay_period_id: copy.pay_period_id).where.not(kind: "payday").standing.exists?
          raise Write::Conflict, "Withdraw the signed reversing entry first."
        end

        state = Exports.export_states_for(locked, [ copy ]).fetch(copy.id)
        batch_rows = state[:sent_rows]
        imported_row = batch_rows.find { |row| row.import_status == "imported" }
        exported_row = imported_row || batch_rows.last
        live_status = state[:export_status]

        if seen_token.blank? || seen_token.to_s != state[:seen_token]
          raise_stale_withdraw_warning!(imported_row:, exported_row:, live_status:, state:, missing_token: seen_token.blank?)
        end

        if imported_row && !acknowledge_imported
          raise ImportedWarning.new(
            "QuickBooks still has journal #{imported_row.journal_number} from this entry. Confirm that you want to withdraw it here.",
            journal_number: imported_row.journal_number,
            code: "imported_in_quickbooks",
            export_status: "imported"
          )
        elsif exported_row && !imported_row && !(acknowledge_exported || acknowledge_imported)
          if exported_row.import_status == "refused"
            raise ImportedWarning.new(
              "Journal #{exported_row.journal_number} was downloaded in a QuickBooks file (marked refused). Confirm that you want to withdraw it here.",
              journal_number: exported_row.journal_number,
              code: "exported_in_quickbooks",
              export_status: "refused"
            )
          elsif exported_row.import_status == "never_arrived"
            warning = Exports.never_arrived_warning(
              started_by: exported_row.export_batch.downloaded_by_name,
              started_at: exported_row.export_batch.created_at,
              marked_by: exported_row.import_status_updated_by_name,
              context: :withdraw
            )
            raise ImportedWarning.new(
              "Journal #{exported_row.journal_number}: #{warning}",
              journal_number: exported_row.journal_number,
              code: "exported_in_quickbooks",
              export_status: "never_arrived"
            )
          else
            raise ImportedWarning.new(
              "Journal #{exported_row.journal_number} was downloaded in a QuickBooks file and nobody has said whether it was imported. Check QuickBooks before withdrawing it here.",
              journal_number: exported_row.journal_number,
              code: "exported_in_quickbooks",
              export_status: "downloaded"
            )
          end
        end

        BooksSignedEntryEvent.create!(company: locked, signed_entry: copy, event_type: "withdrawn", reason: reason,
          recorded_by: actor, recorded_by_name: actor.name)
        audit!(actor, locked, switch, "books_signed_entry#withdraw", copy,
          was_exported: exported_row.present?, was_imported: imported_row.present?, journal_number: exported_row&.journal_number)
        copy.reload
      end
    end

    def raise_stale_withdraw_warning!(imported_row:, exported_row:, live_status:, state:, missing_token: false)
      if missing_token
        raise ImportedWarning.new(
          "Reload this page before withdrawing so Cornerstone can confirm its QuickBooks export status.",
          journal_number: exported_row&.journal_number,
          code: "stale_confirmation",
          export_status: live_status
        )
      elsif live_status == "imported" && imported_row
        who = imported_row.import_status_updated_by_name
        raise ImportedWarning.new(
          "Journal #{imported_row.journal_number} was marked imported#{who ? " by #{who}" : ''} since you opened this page. Reload and confirm that you want to withdraw it here.",
          journal_number: imported_row.journal_number,
          code: "imported_in_quickbooks",
          export_status: "imported"
        )
      elsif live_status == "never_arrived" && exported_row
        warning = Exports.never_arrived_warning(
          started_by: exported_row.export_batch.downloaded_by_name,
          started_at: exported_row.export_batch.created_at,
          marked_by: exported_row.import_status_updated_by_name,
          context: :withdraw
        )
        raise ImportedWarning.new(
          "Journal #{exported_row.journal_number}: #{warning} Reload and confirm before withdrawing it here.",
          journal_number: exported_row.journal_number,
          code: "exported_in_quickbooks",
          export_status: "never_arrived"
        )
      elsif live_status == "downloaded" && exported_row
        who = exported_row.export_batch.downloaded_by_name
        raise ImportedWarning.new(
          "Journal #{exported_row.journal_number} was downloaded by #{who} since you opened this page. Reload and check QuickBooks before withdrawing it here.",
          journal_number: exported_row.journal_number,
          code: "exported_in_quickbooks",
          export_status: "downloaded"
        )
      elsif live_status == "refused" && exported_row
        who = exported_row.import_status_updated_by_name
        raise ImportedWarning.new(
          "Journal #{exported_row.journal_number} was marked refused#{who ? " by #{who}" : ''} since you opened this page. Reload and confirm before withdrawing it here.",
          journal_number: exported_row.journal_number,
          code: "exported_in_quickbooks",
          export_status: "refused"
        )
      elsif (imported_prior = state[:prior_revision_exports].find { |item| item[:import_status] == "imported" })
        raise ImportedWarning.new(
          "Earlier version #{imported_prior[:journal_number]} was marked imported since you opened this page. Reload and try again.",
          journal_number: imported_prior[:journal_number],
          code: "imported_in_quickbooks",
          export_status: live_status
        )
      else
        raise ImportedWarning.new(
          "This entry's QuickBooks export status changed since you opened this page. Reload and try again.",
          journal_number: exported_row&.journal_number,
          code: "exported_in_quickbooks",
          export_status: live_status
        )
      end
    end

    def signed_message(entry)
      return "#{PaydayEntries::PAYROLL_CHANGED}. Withdraw the signed entry, then sign the new one." if entry.payroll_changed?

      "#{entry.signed.signed_by_name} already signed this entry."
    end

    def audit!(actor, company, switch, action, copy, **extra)
      Write.audit!(actor, company, switch, action, copy, subject: "Payroll entry for #{copy.entry_date.iso8601}",
        pay_period_id: copy.pay_period_id, kind: copy.kind, revision: copy.revision, fingerprint: copy.fingerprint, **extra.compact)
    end

    def json(copy, lines: true)
      {
        id: copy.id, kind: copy.kind, source_id: copy.source_id, date: copy.entry_date.iso8601, debit_cents: copy.debit_cents,
        credit_cents: copy.credit_cents, fingerprint: copy.fingerprint, signed_by: copy.signed_by_name, signed_at: copy.created_at.iso8601,
        event: (copy.event && { type: copy.event.event_type, reason: copy.event.reason, by: copy.event.recorded_by_name, at: copy.event.created_at.iso8601 }),
        **(lines ? { lines: copy.lines } : {})
      }
    end
  end
end
