# frozen_string_literal: true

# Calculator for 1099 contractors
#
# Contractors receive gross pay with NO tax withholding:
# - No Federal/Guam income tax withholding
# - No Social Security (employee or employer)
# - No Medicare (employee or employer)
# - No retirement contributions
# - No automatic employee tax/benefit deductions
# - Explicit contractor payroll-field/custom deductions are honored when configured
#
# Gross pay can be:
# - Flat fee (salary_override on PayrollItem)
# - Hourly (hours_worked × pay_rate)
# - Fixed per-period (pay_rate used as flat amount when no hours)
#
class ContractorPayrollCalculator < PayrollCalculator
  def calculate
    calculate_base_gross_for_payroll_fields
    sync_payroll_field_entries_after_base_gross
    calculate_gross_pay
    sync_percentage_payroll_field_entries_after_final_gross
    record_earnings_breakdown
    capture_payroll_reporting_components!
    clear_deduction_state
    zero_out_taxes
    record_payroll_field_employee_deductions
    apply_contractor_named_loan_repayments!
    record_payroll_field_employer_contributions
    calculate_totals
    calculate_net_pay
    update_ytd_on_item
    capture_calculation_context!
  end

  private

  # A worksheet amount (named_loan_payments) suppresses the linked field's
  # mirror (record_payroll_field_employee_deductions), so it posts as the
  # loan's own row, as on a W-2 paycheck: one row at the validated amount; an
  # explicit 0 skips the loan, and without one the field posts the default.
  # Historical recalculations keep the saved rows, as on a W-2 paycheck.
  def apply_contractor_named_loan_repayments!
    return if historical_calculation?

    apply_named_loan_repayments!
  end

  def calculate_gross_pay
    if pay_period.off_cycle_tips_run?
      @base_pay = 0.0
    elsif payroll_item.salary_override.present? && payroll_item.salary_override > 0
      @base_pay = payroll_item.salary_override.to_f
    elsif employee_value(:contractor_pay_type) == "hourly"
      if payroll_item.wage_rate_hours.present?
        calculate_multi_rate_gross_pay
      else
        # Hours Payroll time priced by rate bucket can't fall back to one rate.
        Timekeeping::NativeExactPay.honored(payroll_item)
        rate = BigDecimal(payroll_item.pay_rate.to_s)
        @base_pay = wage_earning_amount(contract_hours(payroll_item.hours_worked, payroll_item.overtime_hours) * rate).to_f
        @overtime_pay = 0.0
        @holiday_pay = 0.0
        @pto_pay = 0.0
        @multi_rate_entries = nil
      end
    else
      @base_pay = payroll_item.pay_rate.to_f
    end

    @overtime_pay ||= 0.0
    @holiday_pay ||= 0.0
    @pto_pay ||= 0.0
    @bonus_amount = payroll_item.bonus.to_f
    @custom_earnings_amount = custom_earnings_total

    payroll_item.gross_pay = (@base_pay + @overtime_pay + @holiday_pay + @pto_pay + @bonus_amount + @custom_earnings_amount + payroll_item.service_charge_wages.to_f).round(2)
  end

  def record_earnings_breakdown
    payroll_item.payroll_item_earnings.clear

    if employee_value(:contractor_pay_type) == "hourly"
      if @multi_rate_entries.present?
        @multi_rate_entries.each do |entry|
          rate = entry[:rate].to_f
          label = entry[:label]

          # One row at the contract rate. The source's REG/OT split stays on
          # the item and its allocations for receipts and conservation.
          build_multi_rate_earning("regular", label, entry[:contract_hours], rate, entry[:contract_pay])
          build_multi_rate_earning("holiday", "#{label} Holiday", entry[:holiday_hours], rate, entry[:holiday_pay])
          build_multi_rate_earning("pto", "#{label} PTO", entry[:pto_hours], rate, entry[:pto_pay])
        end
      else
        build_earning("regular", "Contract Labor", contract_hours(payroll_item.hours_worked, payroll_item.overtime_hours).to_f, payroll_item.pay_rate, @base_pay)
      end
    else
      build_earning("contract_fee", "Contract Fee", nil, nil, @base_pay) if @base_pay > 0
    end

    build_earning("bonus", "Bonus", nil, nil, @bonus_amount) if @bonus_amount > 0
    build_earning("service_charge", "Service Charges", nil, nil, payroll_item.service_charge_wages) if payroll_item.service_charge_wages.to_f > 0

    Array(payroll_item.custom_earnings).each do |ce|
      amt = ce["amount"].to_f
      build_earning("other", ce["label"].presence || "Other Earning", nil, nil, amt) if amt > 0
    end

    payroll_item.active_payroll_adjustments.each do |adjustment|
      amt = adjustment["amount"].to_f
      label = adjustment["label"].presence || PayrollAdjustable::TREATMENT_LABELS[adjustment["treatment"]] || "Payroll Adjustment"
      case adjustment["treatment"]
      when "taxable_addition"
        build_earning("other", label, nil, nil, amt) if amt > 0
      when "non_taxable_addition"
        build_earning("non_taxable", label, nil, nil, amt) if amt > 0
      end
    end

    payroll_item.payroll_field_entries_for_calculation.each do |entry|
      amt = entry.amount.to_f
      next unless entry.active? && amt.positive?

      case entry.tax_treatment
      when "taxable_addition"
        build_earning("other", entry.label, nil, nil, amt)
      when "non_taxable_addition"
        build_earning("non_taxable", entry.label, nil, nil, amt)
      end
    end

    nontax = payroll_item.non_taxable_pay.to_f
    build_earning("non_taxable", "Non-Taxable Pay", nil, nil, nontax) if nontax > 0
  end

  def zero_out_taxes
    payroll_item.withholding_tax = 0
    payroll_item.social_security_tax = 0
    payroll_item.medicare_tax = 0
    payroll_item.additional_withholding = 0
    payroll_item.employer_social_security_tax = 0
    payroll_item.employer_medicare_tax = 0
    payroll_item.additional_medicare_tax = 0
    payroll_item.fit_taxable_wages = 0
    payroll_item.social_security_taxable_wages = 0
    payroll_item.social_security_taxable_tips = 0
    payroll_item.medicare_taxable_wages = 0
    payroll_item.additional_medicare_taxable_wages = 0
    payroll_item.annual_tax_config = nil
    payroll_item.tax_rule_snapshot = {
      "engine" => "contractor_no_withholding",
      "tax_year" => pay_period.pay_date.year,
      "employment_type" => "contractor"
    }
    payroll_item.retirement_payment = 0
    payroll_item.roth_retirement_payment = 0
    payroll_item.employer_retirement_match = 0
    payroll_item.employer_roth_retirement_match = 0
  end

  def clear_deduction_state
    payroll_item.payroll_item_deductions.destroy_all
    payroll_item.payroll_item_deductions.reset
    payroll_item.floor_capped_loan_payments = {} unless historical_calculation?
    payroll_item.loan_payment = 0
    payroll_item.insurance_payment = 0
  end

  def build_earning(category, label, hours, rate, amount)
    payroll_item.payroll_item_earnings.build(
      company_id: pay_period.company_id,
      category: category,
      label: label,
      hours: hours,
      rate: rate,
      amount: saved_earning_amount(amount)
    )
  end

  def build_multi_rate_earning(category, label, hours, rate, amount)
    raw_amount = BigDecimal(hours.to_s) * BigDecimal(rate.to_s)
    # Exact Payroll time cents can outlast hours that round to zero.
    raw_amount = BigDecimal(amount.to_s) if raw_amount.zero?
    return if raw_amount.zero?

    if raw_amount.positive?
      build_earning(category, label, hours, rate, amount)
    else
      build_earning("other", "#{label} correction reversal", nil, nil, amount)
    end
  end

  def calculate_multi_rate_gross_pay
    honored = Timekeeping::NativeExactPay.honored(payroll_item)
    @multi_rate_entries = payroll_item.wage_rate_hours.each_with_index.map do |entry, index|
      rate = BigDecimal(entry["rate"].to_s)
      regular_hours = BigDecimal(entry["regular_hours"].to_s)
      overtime_hours = BigDecimal(entry["overtime_hours"].to_s)
      holiday_hours = BigDecimal(entry["holiday_hours"].to_s)
      pto_hours = BigDecimal(entry["pto_hours"].to_s)
      worked_hours = contract_hours(regular_hours, overtime_hours)
      # Payroll time saves each rate's worked pay in exact cents from the
      # reviewed seconds (straight time at the rate); hours rounded to
      # hundredths would drift from the preview. NativeExactPay decides which
      # paychecks may use them; any other paycheck prices hours x rate.
      contract_pay = if honored[index]
        BigDecimal(entry["regular_pay"].to_s) + BigDecimal(entry["overtime_pay"].to_s)
      else
        wage_earning_amount(worked_hours * rate)
      end

      {
        label: entry["label"],
        rate: rate,
        regular_hours: regular_hours.to_f,
        overtime_hours: overtime_hours.to_f,
        holiday_hours: holiday_hours.to_f,
        pto_hours: pto_hours.to_f,
        contract_hours: worked_hours.to_f,
        contract_pay: contract_pay,
        holiday_pay: wage_earning_amount(holiday_hours * rate),
        pto_pay: wage_earning_amount(pto_hours * rate)
      }
    end

    payroll_item.hours_worked = @multi_rate_entries.sum { |entry| entry[:regular_hours] }
    payroll_item.overtime_hours = @multi_rate_entries.sum { |entry| entry[:overtime_hours] }
    payroll_item.holiday_hours = @multi_rate_entries.sum { |entry| entry[:holiday_hours] }
    payroll_item.pto_hours = @multi_rate_entries.sum { |entry| entry[:pto_hours] }

    @base_pay = @multi_rate_entries.sum { |entry| entry[:contract_pay] }
    @overtime_pay = 0
    @holiday_pay = @multi_rate_entries.sum { |entry| entry[:holiday_pay] }
    @pto_pay = @multi_rate_entries.sum { |entry| entry[:pto_pay] }
  end

  # A contractor earns the contract rate for every hour, including hours the
  # source reports as overtime (OvertimePremium), so both are one quantity.
  def contract_hours(regular_hours, overtime_hours)
    BigDecimal(regular_hours.to_s) + BigDecimal(overtime_hours.to_s)
  end
end
