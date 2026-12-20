# frozen_string_literal: true

module CheckCatchUps
  class Workflow
    class Error < StandardError; end
    class Stale < Error; end

    # Payment dates before this are typos (the app holds no earlier checks),
    # and far-out dates would freeze a preview the database can't store.
    EARLIEST_DATE = Date.new(2000, 1, 1)

    def initialize(company:, actor:)
      @company = company
      @actor = actor
    end

    def preview!(cutoff:)
      locked do
        date = parse_date(cutoff)
        rows = Selection.new(company:, cutoff: date).rows
        preview = previews.create!(cutoff: date, rows:)
        audit!("preview", preview, cutoff: date, row_count: rows.size)
        preview
      end
    end

    # The client chooses a subset and supplies decisions, never the before
    # state, amounts, or proposed links. Preserve the initial version too.
    def save!(preview_id:, selections:)
      locked do
        draft = previews.find(parse_id(preview_id))
        raise Error, "Start from an unsaved preview" if draft.saved_at
        raise Error, "Select checks to catch up" unless selections.is_a?(Array) && selections.any?

        options = selections.index_by { |choice| parse_id(choice[:id]) }
        rows = draft.rows.select { |row| options.key?(row.fetch("id")) }
        raise Error, "Choose each check once from this preview" unless rows.size == selections.size

        verify!(draft, rows)
        rows.each do |row|
          row["decision"] = decision(row, options.fetch(row["id"]))
          row["year_change"] = row["decision"].fetch("year_change")
          row["date_conflict"] = row["decision"].fetch("date_conflict")
        end

        preview = previews.create!(cutoff: draft.cutoff, rows:, saved_at: Time.current)
        audit!("saved", preview, decisions: rows.map { |row| row.slice("id", "decision", "collisions") })
        preview
      end
    end

    def execute!(preview_id:, confirmed_by:, note:)
      locked do
        preview = previews.lock.find(parse_id(preview_id))
        raise Error, "Choose a saved, unused preview" unless preview.saved_at && !preview.executed_at
        unless %w[client staff].include?(confirmed_by) && note.is_a?(String) && note.present?
          raise Error, "Record who confirmed the checks and a note"
        end

        checks = verify!(preview, preview.rows)
        records = preview.rows.map do |row|
          choice = row.fetch("decision")
          decision(row, choice.symbolize_keys)
          record!(checks.fetch(row["id"]), row, preview, confirmed_by, note.strip)
        end
        preview.update!(executed_at: Time.current)
        records
      end
    end

    def reverse!(id:, reason:)
      locked do
        raise Error, "Provide a reversal reason" unless reason.is_a?(String) && reason.present?

        record = CheckCatchUp.where(company:).lock.find(parse_id(id))
        raise Error, "Already reversed" if record.reversed_at

        check = record.non_employee_check
        CheckWriteLock.lock!(company_id: company.id, pay_period_ids: [ record.pay_period_id, check.pay_period_id ])
        check.lock!
        if check.voided? || check.confirmation_number.present? || check.check_reconciliation_events.exists? ||
            check.remittance_settlement_applications.exists? || Selection.pending_proof?(check) ||
            record.recorded_digest != Selection.digest(check) || payroll_blocked?(record)
          raise Error, "Cannot reverse a voided, corrected or reconciled check or one with payment evidence"
        end

        metadata = payment_metadata(record, check)
        check.update!(paid_at: nil, paid_by: nil, payment_date: record.original_date, issued_outside_app: false)
        check.payroll_liability_check_allocations.where(id: record.created_allocation_ids).delete_all
        record.update!(reversed_at: Time.current, reversed_by: actor, reversal_reason: reason.strip)
        audit!("reversed", record, **metadata, reason: record.reversal_reason, removed_allocation_ids: record.created_allocation_ids)
        record
      end
    end

    private

    attr_reader :company, :actor

    def locked
      Current.prevent_view_as_side_effects!
      Company.transaction(requires_new: true) do
        CheckWriteLock.lock!(company_id: company.id)
        company.reload
        @actor = User.lock.find(actor.id)
        if company.test_workspace? || actor.organization_id != company.organization_id ||
            !StaffRolePolicy.allowed?(actor, :catch_up_checks) || !actor.payroll_access_allowed? || !actor.can_access_company?(company.id)
          raise Error, "Only firm admins can catch up checks for this company"
        end

        yield
      end
    end

    def previews
      CheckCatchUpPreview.where(company:, created_by: actor)
    end

    def parse_id(raw)
      id = Integer(raw.to_s, 10, exception: false)
      raise Error, "Choose a valid record" unless id&.positive?

      id
    end

    def parse_date(raw)
      date = Date.iso8601(raw.to_s)
      raise Error, "Choose a date no later than today in Guam" if date > PayrollBusinessClock.today
      raise Error, "Choose a date in #{EARLIEST_DATE.year} or later" if date < EARLIEST_DATE

      date
    rescue Date::Error
      raise Error, "Choose a valid date"
    end

    def decision(row, choice)
      raise Error, "This check is excluded: #{row['exclusion']}" if row["exclusion"]
      if choice[:pay_period_id].present? && choice[:pay_period_id].to_s != row["pay_period_id"].to_s
        raise Error, "Only the proposed FIT payroll can be linked"
      end
      if row["collision"] == "supersede_only"
        raise Error, "This check matches payroll. Review it for supersession."
      end
      reason = choice[:separate_reason]
      if row["collision"] && !(reason.is_a?(String) && reason.present? && choice[:separate_instrument] == true)
        raise Error, "Confirm a separate instrument with a reason for each collision"
      end
      date = parse_date(choice[:assumed_date].nil? ? row["assumed_date"] : choice[:assumed_date])
      if row["link"] && date < Date.iso8601(row.fetch("end_date"))
        raise Error, "The payment date cannot precede the linked payroll's end date"
      end
      if row["tax_year_1099"] && choice[:approve_1099] != true
        raise Error, "Approve the 1099 effect for this check"
      end

      { "assumed_date" => date.iso8601, "tax_year_1099" => (date.year if row["tax_year_1099"]),
        "year_change" => row["original_year"].present? && row["original_year"] != date.year,
        "date_conflict" => row["original_date"].present? && row["original_date"].to_s != date.iso8601,
        "approve_1099" => choice[:approve_1099] == true,
        "separate_instrument" => row["collision"].present?, "separate_reason" => (reason.strip if row["collision"]) }
    end

    def verify!(preview, rows)
      ids = rows.pluck("id")
      periods = rows.flat_map do |row|
        [ row.dig("before", "pay_period_id"), row["pay_period_id"], *row.fetch("collisions").pluck("pay_period_id") ]
      end
      CheckWriteLock.lock!(company_id: company.id, pay_period_ids: periods)
      checks = NonEmployeeCheck.where(company:, id: ids).order(:id).lock.index_by(&:id)
      current = Selection.new(company:, cutoff: parse_date(preview.cutoff)).rows(ids:)
      # The saved flag reflects the edited date. Compare the underlying years
      # (original_year and assumed_date) and all other frozen inputs.
      unless current.map { |row| row.except("year_change", "date_conflict") } == rows.map { |row| row.except("decision", "year_change", "date_conflict") }
        raise Stale, "The checks or payroll changed. Review a new preview."
      end
      checks
    end

    def record!(check, row, preview, confirmed_by, note)
      created_ids = []
      if row["link"] == "new"
        PayrollLiabilityCheckAllocationService.allocate!(non_employee_check: check, entry_ids: row.fetch("entry_ids"))
        created_ids = check.payroll_liability_check_allocations.pluck(:id)
      end
      date = row.dig("decision", "assumed_date")
      # Stale preparation stamps aren't evidence. Keep their before-state in
      # the preview, and retain all real printing history on printed checks.
      check.assign_attributes(prepared_at: nil, prepared_source_updated_at: nil, issued_outside_app: true) unless check.printed?
      check.update!(paid_at: Time.current, paid_by: actor, payment_date: date)
      record = CheckCatchUp.create!(company:, preview:, non_employee_check: check, pay_period_id: row["pay_period_id"],
        recorded_by: actor, confirmed_by:, note:, original_date: row["original_date"], assumed_date: date,
        created_allocation_ids: created_ids, recorded_digest: Selection.digest(check.reload))
      audit!("recorded", record, **payment_metadata(record, check), decision: row["decision"], created_allocation_ids: created_ids)
      record
    end

    def payroll_blocked?(record)
      return false unless record.pay_period_id

      row = record.preview.rows.find { |r| r["id"] == record.non_employee_check_id }
      period = record.pay_period
      postings = PayrollLiabilityEntry.where(id: row.fetch("entry_ids")).select(:payroll_liability_posting_id)
      period.voided? || PayrollLiabilityPosting.reversals.where(source_posting_id: postings).exists? ||
        RemittanceSettlement.unresolved_for_period(period, category: FitLinks::CATEGORY, authority: FitLinks::AUTHORITY).exists?
    end

    def payment_metadata(record, check)
      { payment_id: check.id, pay_period_id: record.pay_period_id || check.pay_period_id, preview_id: record.preview_id,
        subject_name: check.payable_to, confirmed_by: record.confirmed_by, note: record.note,
        original_date: record.original_date, issued_outside_app: check.issued_outside_app? }
    end

    def audit!(action, record, metadata)
      AuditLog.record!(user: actor, organization_id: company.organization_id, company_id: company.id,
        action: "check_catch_ups##{action}", record_type: record.class.name, record_id: record.id, subject_name: metadata[:subject_name], metadata:)
    end
  end
end
