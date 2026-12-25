# frozen_string_literal: true

module CertifiedPayroll
  # CP-1.8a (docs/certified-payroll/BUILD_PLAN.md, SPEC.md §6 item 4): an
  # employee who appears on a certified payroll report still under its
  # retention period keeps their basic record. The Employee model asks here
  # before a destroy, or a save that clears one of BASIC_FIELDS, so the user
  # gets a plain message; the employees triggers refuse the same at the
  # database for any other path.
  #
  # "Appears on" is the database's certified_payroll_employee_hold: a frozen
  # certified line for a held report's project, week and pay period, or a
  # held frozen line on a committed payroll (before any report is built).
  # Only a destroy or a clearing save looks (one query); any other save runs
  # none. A middle name or second address line can be cleared.
  module RetainedEmployee
    # The same fields and function as CertifiedPayrollRetentionGuards
    # (EMPLOYEE_BASIC_FIELDS, EMPLOYEE_HOLD_FUNCTION); the shared spec pins them.
    BASIC_FIELDS = %w[first_name last_name ssn_encrypted address_line1 city state zip phone email].freeze
    HOLD_FUNCTION = "certified_payroll_employee_hold"
    Hold = Data.define(:until_on)

    module_function

    # The strongest hold on the employee, or nil. until_on nil means no end date yet.
    def hold(employee)
      return nil unless employee.persisted?

      sql = ApplicationRecord.sanitize_sql_array([
        "SELECT held, until_on FROM #{HOLD_FUNCTION}(?, ?)",
        employee.id, employee.company_id_in_database
      ])
      held, until_on = ApplicationRecord.connection.select_all(sql).cast_values.first
      held == true ? Hold.new(until_on: until_on) : nil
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
