# frozen_string_literal: true

class AuditRecordSnapshot
  SAFE_FIELDS = {
    "Employee" => %w[
      first_name middle_name last_name name_suffix email email_verified_at phone_confirmed_by_employee_at contact_source
      hire_date termination_date department_id job_title company_job_role_id
      employment_type salary_type pay_rate pay_frequency payment_delivery_method filing_status allowances additional_withholding
      retirement_rate roth_retirement_rate employer_retirement_match_rate employer_roth_match_rate
      business_name contractor_type contractor_pay_type w9_on_file address_line1 address_line2 city state zip phone status
    ],
    "PayPeriod" => %w[
      start_date end_date pay_date scheduled_pay_date pay_date_shift_reason pay_frequency status approved_at committed_at
      run_purpose includes_base_salary includes_recurring_items parallel_run notes
      correction_status voided_at void_reason
    ],
    "Company" => %w[
      name legal_name email phone address_line1 address_line2 city state zip status
      filing_contact_name kind_of_employer employment_code establishment_number
      payroll_intake_source_types payroll_intake_primary_portal_source
    ],
    # Every non-sensitive input staff can edit on a payroll row.
    "PayrollItem" => %w[
      salary_override hours_worked overtime_hours holiday_hours pto_hours bonus reported_tips tips_paid_out tip_pool
      non_taxable_pay service_charge_wages qualified_overtime_compensation loan_deduction loan_payment
      employment_type pay_rate additional_withholding additional_withholding_override withholding_tax_adjustment
      withholding_tax_override check_number check_date check_memo custom_earnings custom_deductions payroll_adjustments
    ]
  }.freeze
  SENSITIVE_PATTERNS = /(ssn|contractor_ein|password|token|secret|cipher|routing|account_number|bank_account|date_of_birth)/i

  class << self
    def pay_period_business_summary(record)
      items = record.payroll_items.financially_reportable
      aggregates = items.reportable.pick(
        Arel.sql("COUNT(*)"),
        Arel.sql("COALESCE(SUM(gross_pay), 0)"),
        Arel.sql("COALESCE(SUM(total_deductions), 0)"),
        Arel.sql("COALESCE(SUM(employer_social_security_tax), 0)"),
        Arel.sql("COALESCE(SUM(employer_medicare_tax), 0)"),
        Arel.sql("COALESCE(SUM(net_pay), 0)")
      )
      {
        status: record.status,
        employee_count: aggregates[0].to_i,
        total_gross: aggregates[1].to_d.to_s("F"),
        total_deductions: aggregates[2].to_d.to_s("F"),
        employer_payroll_taxes: (aggregates[3].to_d + aggregates[4].to_d).to_s("F"),
        total_net: aggregates[5].to_d.to_s("F")
      }
    end

    def changes_for(record)
      return empty_result unless record.respond_to?(:saved_changes)

      safe_fields = SAFE_FIELDS.fetch(record.class.name, [])
      before_values = {}
      after_values = {}
      redacted_fields = []

      record.saved_changes.each do |field, values|
        if field.match?(SENSITIVE_PATTERNS)
          redacted_fields << display_field(field)
        elsif safe_fields.include?(field)
          before_values[field] = serializable(values.first)
          after_values[field] = serializable(values.last)
        end
      end

      {
        before_values: before_values,
        after_values: after_values,
        changed_fields: (before_values.keys | after_values.keys | redacted_fields).sort,
        redacted_fields: redacted_fields.sort
      }
    end

    def values_for(record)
      safe_fields = SAFE_FIELDS.fetch(record.class.name, [])
      safe_fields.each_with_object({}) do |field, values|
        values[field] = serializable(record.public_send(field)) if record.respond_to?(field)
      end
    end

    def changes_from(record, before_values)
      after_snapshot = values_for(record)
      changed_fields = (before_values.keys | after_snapshot.keys).select do |field|
        before_values[field] != after_snapshot[field]
      end.sort

      {
        before_values: before_values.slice(*changed_fields),
        after_values: after_snapshot.slice(*changed_fields),
        changed_fields: changed_fields,
        redacted_fields: []
      }
    end

    def subject_name(record)
      return if record.blank?
      return record.employee&.full_name if record.is_a?(PayrollItem)
      return record.display_name if record.respond_to?(:display_name) && record.display_name.present?
      return record.name if record.respond_to?(:name) && record.name.present?
      return record.full_name if record.respond_to?(:full_name) && record.full_name.present?
      return record.title if record.respond_to?(:title) && record.title.present?
      return record.subject if record.respond_to?(:subject) && record.subject.present?
      return record.email if record.respond_to?(:email) && record.email.present?
      if record.respond_to?(:start_date) && record.respond_to?(:end_date)
        return "#{record.start_date&.strftime('%b %-d, %Y')} – #{record.end_date&.strftime('%b %-d, %Y')}"
      end

      nil
    end

    private

    def empty_result
      { before_values: {}, after_values: {}, changed_fields: [], redacted_fields: [] }
    end

    def display_field(field)
      field.sub(/_encrypted\z/, "")
    end

    def serializable(value)
      value.respond_to?(:iso8601) ? value.iso8601 : value
    end
  end
end
