# frozen_string_literal: true

module CertifiedPayroll
  # Reset certified pay (docs/certified-payroll/CALCULATION_DESIGN.md §1.4
  # step 3): the only way to clear a paycheck's certified-calculated marker.
  # An explicit staff action with a reason, on a draft or calculated run (an
  # approved run is released first). It removes certified pay, never creates
  # it, so it works whether the switch is open or closed and whether or not
  # the company is entitled. Certified entries are left alone.
  #
  # One transaction under Organization FOR SHARE -> Company -> the run: the
  # audit row, then the paycheck's earning rows and certified lines, then a
  # single UPDATE that zeros its hours and pay, drops the certified record and
  # clears the marker, then the run's calculation is invalidated. The database
  # trigger accepts the marker clear only in exactly that state.
  module ResetPay
    class Invalid < StandardError; end

    ACTION = "certified_payroll#reset_pay"
    ZEROED_COLUMNS = %w[
      hours_worked overtime_hours gross_pay net_pay withholding_tax social_security_tax medicare_tax additional_medicare_tax
      employer_social_security_tax employer_medicare_tax fit_taxable_wages social_security_taxable_wages medicare_taxable_wages
      additional_medicare_taxable_wages total_deductions total_additions retirement_payment roth_retirement_payment
      employer_retirement_match employer_roth_retirement_match loan_payment insurance_payment qualified_overtime_compensation
    ].freeze

    module_function

    def call!(payroll_item:, actor:, reason:)
      # A string only: a list or object isn't a reason (review round 2).
      reason = reason.is_a?(String) ? reason.strip : ""
      raise Invalid, "Give a reason for resetting certified pay." if reason.empty?

      PayPeriodWorksheetDrafts.with_lock(payroll_item.pay_period, actor: actor) do
        run = payroll_item.pay_period
        item = PayrollItem.lock.find(payroll_item.id)
        name = item.employee.full_name
        raise Invalid, "#{name}'s pay on this payroll isn't certified pay, so there is nothing to reset." if item.certified_calculated_at.nil?
        if run.committed? || run.committed_at.present? || run.voided?
          raise Invalid, "This payroll is final, so certified pay on it can't be reset. Correct it on a correction run."
        end

        PayrollFrozenLines.release!(run, reason: "Certified pay was reset for #{name}.") if run.approved?
        raise Invalid, "Certified pay can be reset only on a draft or calculated payroll." unless run.reload.status.in?(Lines::EDITABLE_STATUSES)

        before = item.attributes.slice(*ZEROED_COLUMNS, "holiday_hours", "pto_hours", "certified_calculated_at", "certified_calculated_switch_id")
        before["certified_lines"] = PayrollItemCertifiedLine.where(payroll_item_id: item.id).count
        before["wage_rate_hours"] = item.wage_rate_hours
        AuditLog.record!(user: actor, company_id: item.company_id, action: ACTION, record_type: "PayrollItem",
          record_id: item.id, subject_name: name, metadata: { reason: reason, pay_period_id: run.id, employee_id: item.employee_id,
            changed_fields: ZEROED_COLUMNS + %w[wage_rate_hours certified_calculated_at certified_calculated_switch_id],
            before_values: before.as_json })

        PayrollItemEarning.where(payroll_item_id: item.id).delete_all
        PayrollItemCertifiedLine.where(payroll_item_id: item.id).delete_all
        data = item.custom_columns_data.is_a?(Hash) ? item.custom_columns_data.deep_dup : {}
        if data["wage_rate_hours"].is_a?(Array)
          data["wage_rate_hours"] = data["wage_rate_hours"].map do |entry|
            entry.is_a?(Hash) ? entry.merge("regular_hours" => 0, "overtime_hours" => 0) : entry
          end
        end
        context = item.calculation_context_snapshot.to_h.except(PaycheckCalculation::CONTEXT_KEY)
        PayrollItem.where(id: item.id).update_all(
          ZEROED_COLUMNS.index_with(0).merge("custom_columns_data" => data, "calculation_context_snapshot" => context,
            "certified_calculated_at" => nil, "certified_calculated_switch_id" => nil, "updated_at" => Time.current)
        )
        run.invalidate_calculation!(reason: "Certified pay was reset for #{name}.")
        item.reload
      end
    end
  end
end
