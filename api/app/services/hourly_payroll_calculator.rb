# frozen_string_literal: true

# Calculator for hourly employees
#
# Gross pay = (regular hours × rate) + (overtime hours × rate × 1.5) + tips + bonus
#
class HourlyPayrollCalculator < PayrollCalculator
  def calculate
    normalize_tips_paid_out_into_reported_tips!
    calculate_base_gross_for_payroll_fields
    sync_payroll_field_entries_after_base_gross
    calculate_gross_pay
    sync_percentage_payroll_field_entries_after_final_gross
    record_earnings_breakdown
    capture_payroll_reporting_components!
    calculate_retirement_contributions

    calculate_taxes(withholding_gross: taxable_wages_for_withholding)
    apply_employee_deductions
    calculate_totals
    calculate_net_pay
    update_ytd_on_item
    capture_calculation_context!
  end

  private

  def calculate_gross_pay
    @certified_cash_fringe_pay = BigDecimal("0")
    if certified_payroll.delegates?
      calculate_certified_gross_pay
    elsif historical_calculation? && (frozen = certified_historical_lines)
      calculate_certified_gross_pay_from(frozen)
    else
      if payroll_item.wage_rate_hours.present?
        calculate_multi_rate_gross_pay
      else
        # Hours Payroll time priced by rate bucket can't fall back to one rate.
        Timekeeping::NativeExactPay.honored(payroll_item)
        calculate_single_rate_gross_pay
      end
      @certified_lines = [] unless historical_calculation?
    end

    @tips_amount = BigDecimal(payroll_item.reported_tips.to_s)
    @bonus_amount = BigDecimal(payroll_item.bonus.to_s)
    @custom_earnings_amount = BigDecimal(custom_earnings_total.to_s)

    total = @regular_pay + @overtime_pay + @holiday_pay + @pto_pay + @tips_amount + @bonus_amount + @custom_earnings_amount + payroll_item.service_charge_wages.to_f.to_d + @certified_cash_fringe_pay
    payroll_item.gross_pay = total.round(2)
  end

  # docs/certified-payroll/CALCULATION_DESIGN.md §1.2: certified entries are
  # the only source of hours worked. Holiday and PTO stay on the worksheet.
  def calculate_certified_gross_pay
    week = certified_payroll.week
    apply_certified_lines(week.lines)
    payroll_item.hours_worked = CertifiedPayroll::PaycheckCalculation.round2(week.regular_hours)
    payroll_item.overtime_hours = CertifiedPayroll::PaycheckCalculation.round2(week.overtime_hours)
    payroll_item.certified_calculated_switch_id = certified_payroll.activation.id
    payroll_item.certified_calculated_at ||= Time.current
    @certified_lines = week.lines
  end

  # §3.5: a historical recalculation rebuilds certified pay from the frozen
  # lines, with no resolver call, rounding or allocation.
  def calculate_certified_gross_pay_from(frozen)
    apply_certified_lines(frozen)
    payroll_item.hours_worked = CertifiedPayroll::PaycheckCalculation.round2(frozen.sum(BigDecimal("0"), &:regular_hours))
    payroll_item.overtime_hours = CertifiedPayroll::PaycheckCalculation.round2(frozen.sum(BigDecimal("0"), &:overtime_hours))
  end

  def apply_certified_lines(lines)
    @certified_earning_lines = lines
    @regular_pay = lines.sum(BigDecimal("0")) { |line| line.st_basic_amount.to_d }
    @overtime_pay = lines.sum(BigDecimal("0")) { |line| line.ot_premium_amount.to_d }
    @certified_cash_fringe_pay = lines.sum(BigDecimal("0")) { |line| line.cash_fringe_amount.to_d }
    calculate_certified_leave_pay
  end

  # Holiday and PTO hours are paid as today, from the rate buckets when the
  # paycheck has them (their regular and overtime parts are certified), else
  # at the paycheck rate.
  def calculate_certified_leave_pay
    if payroll_item.wage_rate_hours.present?
      @multi_rate_entries = payroll_item.wage_rate_hours.map do |entry|
        rate = BigDecimal(entry["rate"].to_s)
        holiday_hours = BigDecimal(entry["holiday_hours"].to_s)
        pto_hours = BigDecimal(entry["pto_hours"].to_s)
        { label: entry["label"], rate: rate, regular_hours: 0.0, overtime_hours: 0.0,
          holiday_hours: holiday_hours.to_f, pto_hours: pto_hours.to_f, regular_pay: BigDecimal("0"), overtime_pay: BigDecimal("0"),
          holiday_pay: wage_earning_amount(holiday_hours * rate), pto_pay: wage_earning_amount(pto_hours * rate) }
      end
      payroll_item.holiday_hours = @multi_rate_entries.sum { |entry| entry[:holiday_hours] }
      payroll_item.pto_hours = @multi_rate_entries.sum { |entry| entry[:pto_hours] }
      @holiday_pay = @multi_rate_entries.sum(BigDecimal("0")) { |entry| entry[:holiday_pay] }
      @pto_pay = @multi_rate_entries.sum(BigDecimal("0")) { |entry| entry[:pto_pay] }
    else
      rate = BigDecimal(payroll_item.pay_rate.to_s)
      @holiday_pay = wage_earning_amount(BigDecimal(payroll_item.holiday_hours.to_s) * rate)
      @pto_pay = wage_earning_amount(BigDecimal(payroll_item.pto_hours.to_s) * rate)
      @multi_rate_entries = nil
    end
  end

  def record_earnings_breakdown
    payroll_item.payroll_item_earnings.clear

    if @multi_rate_entries.present?
      @multi_rate_entries.each do |entry|
        rate = entry[:rate].to_f
        label = entry[:label]

        build_multi_rate_earning("regular", label, entry[:regular_hours], rate, entry[:regular_pay])
        build_multi_rate_earning("overtime", "#{label} OT", entry[:overtime_hours],
          entry[:overtime_rate] || entry[:rate] * BigDecimal("1.5"), entry[:overtime_pay])
        build_multi_rate_earning("holiday", "#{label} Holiday", entry[:holiday_hours], rate, entry[:holiday_pay])
        build_multi_rate_earning("pto", "#{label} PTO", entry[:pto_hours], rate, entry[:pto_pay])
      end
    else
      rate = payroll_item.pay_rate.to_f

      unless @certified_earning_lines
        build_earning("regular", "Regular Pay", payroll_item.hours_worked, rate, @regular_pay) if @regular_pay > 0
        build_earning("overtime", "Overtime Pay", payroll_item.overtime_hours, rate * 1.5, @overtime_pay) if @overtime_pay > 0
      end
      build_earning("holiday", "Holiday Pay", payroll_item.holiday_hours, rate, @holiday_pay) if @holiday_pay > 0
      build_earning("pto", "PTO Pay", payroll_item.pto_hours, rate, @pto_pay) if @pto_pay > 0
    end
    certified_rows = build_certified_earnings if @certified_earning_lines

    build_earning("tips", "Tips", nil, nil, @tips_amount) if @tips_amount > 0
    build_earning("service_charge", "Service Charges", nil, nil, payroll_item.service_charge_wages) if payroll_item.service_charge_wages.to_f > 0
    build_earning("bonus", "Bonus", nil, nil, @bonus_amount) if @bonus_amount > 0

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
    label_certified_earnings!(certified_rows) if certified_rows
  end

  # §4.1: certified rows sit where the regular and overtime rows would, before tips.
  def build_certified_earnings
    CertifiedPayroll::EarningRows.build(@certified_earning_lines).map do |row|
      [ row, build_earning(row.category, row.label, row.hours, row.rate, row.amount) ]
    end
  end

  # A certified label never equals another earning row's label (label rule 4).
  def label_certified_earnings!(certified_rows)
    built = certified_rows.map(&:last)
    others = payroll_item.payroll_item_earnings.reject { |earning| built.any? { |row| row.equal?(earning) } }.map(&:label)
    rows = certified_rows.map(&:first)
    CertifiedPayroll::EarningRows.label!(rows, others)
    certified_rows.each { |row, earning| earning.label = row.label }
  end

  def certified_historical_lines
    return @certified_historical_lines if defined?(@certified_historical_lines)

    @certified_historical_lines = certified_payroll.historical_lines(@calculation_context)
  end

  def calculate_single_rate_gross_pay
    rate = BigDecimal(payroll_item.pay_rate.to_s)

    @regular_pay = wage_earning_amount(BigDecimal(payroll_item.hours_worked.to_s) * rate)
    @overtime_pay = wage_earning_amount(BigDecimal(payroll_item.overtime_hours.to_s) * rate * BigDecimal("1.5"))
    @holiday_pay = wage_earning_amount(BigDecimal(payroll_item.holiday_hours.to_s) * rate)
    @pto_pay = wage_earning_amount(BigDecimal(payroll_item.pto_hours.to_s) * rate)
    @multi_rate_entries = nil
  end

  def calculate_multi_rate_gross_pay
    honored = Timekeeping::NativeExactPay.honored(payroll_item)
    @multi_rate_entries = payroll_item.wage_rate_hours.each_with_index.map do |entry, index|
      rate = BigDecimal(entry["rate"].to_s)
      regular_hours = BigDecimal(entry["regular_hours"].to_s)
      overtime_hours = BigDecimal(entry["overtime_hours"].to_s)
      holiday_hours = BigDecimal(entry["holiday_hours"].to_s)
      pto_hours = BigDecimal(entry["pto_hours"].to_s)
      # Payroll time saves each rate's worked pay in exact cents from the
      # reviewed seconds: straight time at the rate, and overtime at the rate
      # plus half the workweek's weighted regular rate (29 CFR 778.115). Hours
      # rounded to hundredths would drift from those cents. NativeExactPay
      # decides which paychecks may use them.
      exact = honored[index]
      regular_pay = exact ? BigDecimal(entry["regular_pay"].to_s) : wage_earning_amount(regular_hours * rate)
      overtime_pay = exact ? BigDecimal(entry["overtime_pay"].to_s) : wage_earning_amount(overtime_hours * rate * BigDecimal("1.5"))
      overtime_rate = if exact && overtime_hours.positive?
        (overtime_pay / overtime_hours).round(6)
      else
        rate * BigDecimal("1.5")
      end

      {
        label: entry["label"],
        rate: rate,
        overtime_rate: overtime_rate,
        regular_hours: regular_hours.to_f,
        overtime_hours: overtime_hours.to_f,
        holiday_hours: holiday_hours.to_f,
        pto_hours: pto_hours.to_f,
        regular_pay: regular_pay,
        overtime_pay: overtime_pay,
        holiday_pay: wage_earning_amount(holiday_hours * rate),
        pto_pay: wage_earning_amount(pto_hours * rate)
      }
    end

    payroll_item.hours_worked = @multi_rate_entries.sum { |entry| entry[:regular_hours] }
    payroll_item.overtime_hours = @multi_rate_entries.sum { |entry| entry[:overtime_hours] }
    payroll_item.holiday_hours = @multi_rate_entries.sum { |entry| entry[:holiday_hours] }
    payroll_item.pto_hours = @multi_rate_entries.sum { |entry| entry[:pto_hours] }

    @regular_pay = @multi_rate_entries.sum { |entry| entry[:regular_pay] }
    @overtime_pay = @multi_rate_entries.sum { |entry| entry[:overtime_pay] }
    @holiday_pay = @multi_rate_entries.sum { |entry| entry[:holiday_pay] }
    @pto_pay = @multi_rate_entries.sum { |entry| entry[:pto_pay] }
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
end
