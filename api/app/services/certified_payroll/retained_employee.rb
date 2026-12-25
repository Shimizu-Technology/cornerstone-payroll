# frozen_string_literal: true

module CertifiedPayroll
  # CP-1.8a (docs/certified-payroll/BUILD_PLAN.md, SPEC.md §6 item 4): an
  # employee who appears on a certified payroll report still under its
  # retention period keeps their basic record. The Employee model asks here
  # before a destroy, or a save that clears one of BASIC_FIELDS, so the user
  # gets a plain message; the employees triggers refuse the same at the
  # database for any other path.
  #
  # "Appears on" means a frozen certified line for one of the report's
  # projects on one of its pay periods. Only a destroy or a clearing save
  # looks; any other save runs no query.
  module RetainedEmployee
    BASIC_FIELDS = %w[first_name middle_name last_name ssn_encrypted address_line1 address_line2 city state zip phone email].freeze
    Hold = Data.define(:until_on)

    module_function

    # The strongest hold on the employee, or nil. until_on nil means no end date yet.
    def hold(employee)
      return nil unless employee.persisted?

      held = CertifiedPayrollReport.unscoped
        .joins("JOIN payroll_item_certified_lines l ON l.company_id = certified_payroll_reports.company_id " \
               "AND l.project_id = certified_payroll_reports.project_id AND l.pay_period_id = ANY (certified_payroll_reports.source_pay_period_ids)")
        .where("l.company_id = ? AND l.employee_id = ?", employee.company_id, employee.id)
        .where("certified_payroll_reports.retention_locked_until IS NULL OR certified_payroll_reports.retention_locked_until >= CURRENT_DATE")
        .order(Arel.sql("certified_payroll_reports.retention_locked_until DESC NULLS FIRST"))
        .limit(1)
        .pluck(:retention_locked_until)
      held.empty? ? nil : Hold.new(until_on: held.first)
    end

    def clearing?(employee)
      BASIC_FIELDS.any? do |field|
        next false unless employee.will_save_change_to_attribute?(field)

        before, after = employee.attribute_change_to_be_saved(field)
        before.to_s.strip.present? && after.to_s.strip.empty?
      end
    end

    def message(hold, action)
      kept = hold.until_on ? "until #{hold.until_on.strftime('%b %-d, %Y')}" : "until its project's completion date is set and its retention period ends"
      "This employee appears on a certified payroll report that must be kept #{kept} (29 CFR 5.5(a)(3)), " \
        "so their name, SSN, address, phone and email can't be #{action}."
    end
  end
end
