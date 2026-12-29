# frozen_string_literal: true

module PayrollSubmissions
  # Client extra hours for someone whose row in this import brings no hours
  # (in neither file, or only in the tips sheet) land on the paycheck already
  # saved on this payroll. Where that paycheck came from decides what happens:
  #
  # - :none     no saved paycheck, or an empty one: the hours go on as usual.
  # - :imported an earlier portal import of this payroll wrote it and nothing
  #             changed it since: it is rebuilt from this import, so nothing
  #             an earlier file brought survives (clear_imported!).
  # - :saved    anything else (staff entered or changed it, or we can't tell):
  #             the row is refused in preview and apply and nothing changes.
  #
  # "Nothing changed it since" uses only what the app keeps: an apply writes
  # its paychecks between its portal selection's applied_at (set first) and
  # its package's applied_at (set last), all under the pay period lock that
  # staff edits also take. A paycheck saved after the last apply that wrote
  # it has an updated_at past that window. Recalculating counts as a change:
  # when we can't tell, we refuse.
  module SavedPaycheck
    module_function

    def classify(item, pay_period:)
      return :none if item.nil? || !item.persisted? || empty?(item, pay_period)
      return :imported if written_by_import_unchanged?(item, pay_period)

      :saved
    end

    def refusal(employee)
      "#{employee.full_name} already has a paycheck saved on this payroll. " \
        "Add these hours there by hand, or decline with a reason."
    end

    # Takes out everything an earlier import put on the paycheck, so this
    # import's row (and the client's hours) rebuild it from nothing. Rate,
    # employment and default adjustments are set again by the import itself.
    def clear_imported!(item)
      item.hours_worked = 0
      item.overtime_hours = 0
      item.pto_hours = 0
      item.holiday_hours = 0
      item.clear_wage_rate_hours!
      item.reported_tips = 0
      item.tips = 0
      item.tips_paid_out = 0
      item.tip_pool = nil
      item.loan_deduction = 0
      item.loan_payment = 0
      item.bonus = 0
      item.bonus_source = nil
      item.imported_bonus = nil
      item.non_taxable_pay = 0
      item.insurance_payment = 0
      item.custom_earnings = []
      item.custom_deductions = []
      imported = item.payroll_item_field_entries.select { |entry| entry.source == "import" }
      item.payroll_item_field_entries.destroy(*imported) if imported.any?
      item.custom_columns_data = item.custom_columns_data.to_h.except(
        "tip_components", "client_change_evidence", "wage_rate_hours", "imported_hours", "mosa_imported_hours"
      )
    end

    # Nothing entered: no hours of any kind, no job lines, no money, no
    # overrides or one-time items, and the profile's own rate. A hand-set
    # rate with zero hours, or PTO alone, is saved work.
    def empty?(item, pay_period)
      hours = %i[hours_worked overtime_hours pto_hours holiday_hours].sum { |field| item.public_send(field).to_d }
      job_hours = Array(item.wage_rate_hours).sum do |entry|
        entry.to_h.stringify_keys.values_at("regular_hours", "overtime_hours", "holiday_hours", "pto_hours").sum(&:to_d)
      end
      money = %i[reported_tips tips tips_paid_out loan_deduction loan_payment bonus imported_bonus non_taxable_pay insurance_payment]
        .sum { |field| item.public_send(field).to_d.abs }
      overrides = %i[salary_override withholding_tax_override withholding_tax_adjustment additional_withholding_override]
        .any? { |field| !item.public_send(field).nil? }
      one_time = Array(item.custom_earnings).any? || Array(item.custom_deductions).any? ||
        item.named_loan_payments.to_h.any? || item.payroll_adjustments_overridden? ||
        item.payroll_item_field_entries.any? { |entry| entry.source != "employee_default" }
      rate = item.employee.default_payroll_rate_on(pay_period.end_date)

      hours.zero? && job_hours.zero? && money.zero? && !overrides && !one_time &&
        item.correction_for_payroll_item_id.nil? && item.check_number.blank? && !item.voided? &&
        rate.present? && item.pay_rate.to_d == rate.to_d
    end

    def written_by_import_unchanged?(item, pay_period)
      return false unless item.import_origin == "intake"

      stamp = item.updated_at
      selection = PayrollSubmissionImport.joins(:payroll_import)
        .where(payroll_imports: { pay_period_id: pay_period.id, status: "applied" })
        .where.not(applied_at: nil).where(applied_at: ..stamp)
        .order(applied_at: :desc, id: :desc).first
      finished = selection&.payroll_import&.payroll_intake_session&.applied_at
      finished.present? && stamp <= finished
    end
  end
end
