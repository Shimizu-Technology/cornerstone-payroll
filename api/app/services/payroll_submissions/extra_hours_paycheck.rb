# frozen_string_literal: true

require "digest"

module PayrollSubmissions
  # File rows already have a separate overwrite review. Without a file row, the
  # client can only add hours to a blank paycheck or replace their own hours.
  module ExtraHoursPaycheck
    IGNORED_COLUMNS = %w[id created_at updated_at annual_tax_config_id gross_pay net_pay
      withholding_tax social_security_tax medicare_tax additional_medicare_tax employer_social_security_tax
      employer_medicare_tax fit_taxable_wages social_security_taxable_wages social_security_taxable_tips
      medicare_taxable_wages additional_medicare_taxable_wages
      total_additions total_deductions ytd_gross ytd_medicare_tax ytd_net ytd_retirement ytd_roth_retirement
      ytd_social_security_tax ytd_withholding_tax tax_rule_snapshot retirement_rule_snapshot].freeze
    COMPARED_COLUMNS = %w[additional_withholding additional_withholding_override bonus bonus_source
      calculation_context_snapshot cash_tips_reported check_date check_memo check_number check_prepared_at
      check_prepared_source_updated_at check_print_count check_printed_at company_id correction_for_payroll_item_id
      correction_reason custom_columns_data custom_deductions custom_earnings employee_id employer_retirement_match
      employer_roth_retirement_match employment_type holiday_hours hours_worked import_source imported_bonus
      insurance_payment loan_deduction loan_payment named_loan_payments non_taxable_pay overtime_hours
      pay_period_id pay_rate payment_delivery_method payroll_adjustments pto_hours qualified_overtime_compensation replaced_check_number
      reported_tips reprint_of_check_number retirement_payment roth_retirement_payment salary_override
      scheduled_hours service_charge_wages timekeeping_context_snapshot timekeeping_source tip_pool tips
      tips_paid_out void_reason payroll_reversal_reason payroll_reversed_at payroll_reversed_by_id voided
      voided_at voided_by_user_id withholding_tax_adjustment withholding_tax_override financial_correction_origin_item_id
      import_origin hours_source_key certified_calculated_at certified_calculated_switch_id].freeze
    CALCULATED_CONTEXT_KEYS = %w[version intake_setup_fingerprint employee employee_deductions
      payroll_field_assignments retirement_election paycheck_input_fingerprint earnings_rounding
      item_payment_delivery_method employee_payment_default_at_calculation preserved_entered_rates
      built_in_employer_match_mirrors].freeze
    EARNING_IDS = %w[id payroll_item_id created_at updated_at].freeze
    ZERO_IMPORT_HOURS = { "regular_hours" => "0.0", "overtime_hours" => "0.0" }.freeze
    # PayrollIntakeRow contains the source file and points at its destination.
    # It is import evidence, so the exception still covers hours it applied.
    OTHER_PAYCHECK_CHILDREN = {
      "CheckNonClearingProof" => :payroll_item_id,
      "EmployeeDocument" => :payroll_item_id,
      "EmployeeLoanScheduleEntry" => :payroll_item_id,
      "PayrollBridgeOverlapDecision" => :payroll_item_id,
      "PayrollBridgeOverlapHead" => :payroll_item_id,
      "PayrollHistoryReviewItem" => :payroll_item_id,
      "PayrollItem" => :financial_correction_origin_item_id,
      "TimeTrackingCorrectionDisposition" => :corrective_payroll_item_id,
      "TimeTrackingFinancialCorrectionLink" => :predecessor_payroll_item_id,
      "Timecard" => :applied_payroll_item_id,
      "YearEndBox12Classification" => :payroll_item_id
    }.freeze

    module_function

    def file_row?(row)
      row.present? && !row[:payroll_setup_only]
    end

    def refusal(item:, employee:, pay_period:, source_row:, submission:)
      return if file_row?(source_row) || !item

      if item.attribute_names.sort == (COMPARED_COLUMNS + IGNORED_COLUMNS).sort
        # The client's approved paid time off sits on top and is put back after.
        paid_leave = PayrollIntake::ClientPaidLeave.on(item).present?
        own = PayrollIntake::ClientPaidLeave.without(item)
        return if blank?(own, employee, pay_period) || earlier_hours_only?(own, employee, pay_period, submission, paid_leave: paid_leave)
        return if PayrollIntake::ClientPaidLeave.only_reason?(item)
      end

      saved_paycheck_message(employee.full_name)
    end

    def saved_paycheck_message(name)
      "#{name} already has a paycheck with saved entries and is missing from the files. Enter the extra hours on the payroll worksheet."
    end

    def fingerprint(item)
      item ? Digest::SHA256.hexdigest([ item.id, inputs(item) ].to_json) : "missing"
    end

    def blank?(item, employee, pay_period)
      inputs(item) == inputs(blank_item(employee, pay_period)) && children_empty?(item)
    end

    def blank_item(employee, pay_period)
      date = pay_period.end_date
      PayrollItem.new(pay_period: pay_period, company_id: pay_period.company_id, employee: employee,
        employment_type: employee.payroll_compensation_on(date).employment_type,
        pay_rate: employee.default_payroll_rate_on(date).to_d.round(2),
        payment_delivery_method: employee.payment_delivery_method.presence || "paper_check",
        additional_withholding: employee.additional_withholding.to_d.round(2)).tap do |item|
        item.sync_default_payroll_adjustments!
      end
    end

    def inputs(item)
      item.attributes.except(*IGNORED_COLUMNS).tap do |attributes|
        # This snapshot also records an instruction to reprice or retain a
        # payment choice. Keep those instructions in the input comparison.
        context = attributes.fetch("calculation_context_snapshot").to_h.except(*CALCULATED_CONTEXT_KEYS)
        context.delete("payment_delivery_method_overridden") if context["payment_delivery_method_overridden"] == false
        attributes["calculation_context_snapshot"] = context
        attributes["cash_tips_reported"] ||= 0
        data = attributes.fetch("custom_columns_data")
        next unless data.is_a?(Hash)

        # Who owns the paid time off is no input; the hours are compared above.
        data = data.except(PayrollIntake::ClientPaidLeave::KEY)
        data.delete("requested_loan_deduction") if data["requested_loan_deduction"] == "0.0"
        if data[PayrollItem::CUSTOM_EARNINGS_SOURCE_KEY] == PayrollItem::EMPLOYEE_DEFAULT_ADJUSTMENTS_SOURCE && attributes["custom_earnings"].blank?
          data.delete(PayrollItem::CUSTOM_EARNINGS_SOURCE_KEY)
        end
        attributes["custom_columns_data"] = data
      end
    end

    def children_empty?(item, except: nil)
      PayrollItem.reflect_on_all_associations.reject { |association| association.belongs_to? || association.name == except }.none? do |association|
        item.association(association.name).scope.exists?
      end && OTHER_PAYCHECK_CHILDREN.none? { |model, foreign_key| model.constantize.exists?(foreign_key => item.id) }
    end

    def earlier_hours_only?(item, employee, pay_period, submission, paid_leave: false)
      evidence = item.custom_columns_data.to_h["client_change_evidence"]
      return false unless evidence.is_a?(Hash) && evidence["kind"] == "extra_hours"
      return false unless item.import_source.in?(%w[mosa_revel cornerstone_workbook])
      return false unless evidence["employee_id"].to_s == employee.id.to_s
      return false unless submission.period.submissions.exists?(
        id: evidence["submission_id"], company_id: pay_period.company_id, revision: ..submission.revision)
      return false unless evidence.values_at("baseline_regular_hours", "baseline_overtime_hours").all? do |hours|
        BigDecimal(hours.to_s, exception: false)&.zero?
      end
      return false unless blank_allocations?(evidence)
      return false unless evidence["applied_allocations"].is_a?(Array) && evidence["applied_allocations"].any?
      # Paid time off that isn't the client's fails the comparison below.
      applier = PayrollIntake::ClientChangeApplier
      return false unless evidence["applied_hours"].to_h.slice(*applier::EVIDENCE_HOURS) == applier.evidence_hours(item)

      expected = blank_item(employee, pay_period)
      expected.hours_worked = evidence["applied_regular_hours"]
      expected.overtime_hours = evidence["applied_overtime_hours"]
      return false unless expected.hours_worked && expected.overtime_hours

      # The app writes one of two rates beside job hours: the profile rate when
      # it imports, or the primary (or first) job's rate when it recalculates
      # (PayrollWageRateInput.reprice_saved!). Any other rate was set by hand.
      job = evidence["applied_allocations"].find { |line| line["is_primary"] } || evidence["applied_allocations"].first
      app_rates = [ employee.payroll_rate_on(pay_period.end_date), job["rate"] ].map { |rate| rate.to_d.round(2) }
      return false unless app_rates.include?(item.pay_rate.to_d)
      expected.pay_rate = item.pay_rate

      expected.custom_columns_data = expected.custom_columns_data.merge(
        "client_change_evidence" => evidence,
        "wage_rate_hours" => applier.evidence_allocations(evidence["applied_allocations"]),
        "imported_hours" => ZERO_IMPORT_HOURS,
        "mosa_imported_hours" => ZERO_IMPORT_HOURS
      )
      expected.import_source = item.import_source
      expected.import_origin = "intake"
      expected.hours_source_key = expected.import_source
      if expected.import_source == "mosa_revel"
        expected.hours_source_key = "manual" if evidence["from_workbook_only"] || !evidence.key?("from_workbook_only")
        expected.custom_columns_data = expected.custom_columns_data.merge("missing_source_hours" => false, "mosa_missing_revel_hours" => false)
      end
      if evidence["applied_job_choice"]
        expected.custom_columns_data = expected.custom_columns_data.merge("mosa_wage_rate_choice" => evidence["applied_job_choice"])
      end
      inputs(expected) == inputs(item) &&
        children_empty?(item, except: :payroll_item_earnings) &&
        same_hourly_earnings?(item, expected, paid_leave: paid_leave)
    end

    def blank_allocations?(evidence)
      allocations = evidence["baseline_allocations"]
      return false unless allocations.is_a?(Array)
      return true if allocations.empty?

      # The MoSa writer can preselect one saved job before adding any hours.
      # An existing zero-hour job row without that proof is still saved input.
      choice = evidence["applied_job_choice"]
      allocations.one? && choice.is_a?(Hash) && allocations.first["employee_wage_rate_id"] == choice["employee_wage_rate_id"] &&
        PayrollIntake::ClientChangeApplier.evidence_allocations(allocations).first.values_at(*PayrollWageRateInput::HOUR_ATTRIBUTES).all? { |hours| BigDecimal(hours.to_s, exception: false)&.zero? }
    end

    # paid_leave: the saved lines still show the paid time off taken off item.
    def same_hourly_earnings?(item, expected, paid_leave: false)
      return false unless PayrollItemEarning.column_names.sort == (EARNING_IDS + %w[company_id category label hours rate amount]).sort

      earnings = expected.wage_rate_hours.flat_map do |line|
        regular_rate = line.fetch("rate").to_d
        overtime_rate = regular_rate * 1.5.to_d
        [
          [ "regular", line.fetch("label"), line.fetch("regular_hours").to_d, regular_rate ],
          [ "overtime", "#{line.fetch('label')} OT", line.fetch("overtime_hours").to_d, overtime_rate ]
        ]
      end.filter_map do |category, label, hours, rate|
        next if hours.zero? || rate.zero? # Calculate writes no line for a $0 job

        PayrollItemEarning.new(company_id: item.company_id, category: category, label: label, hours: hours, rate: rate,
          amount: PayrollEarningsRounding.line_amount(hours * rate)).attributes.except(*EARNING_IDS)
      end
      saved = item.payroll_item_earnings.reject { |row| paid_leave && row.category == "pto" }
      saved.map { |row| row.attributes.except(*EARNING_IDS) }.tally == earnings.tally
    end
  end
end
