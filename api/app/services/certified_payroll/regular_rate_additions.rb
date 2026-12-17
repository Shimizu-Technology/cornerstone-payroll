# frozen_string_literal: true

module CertifiedPayroll
  # Pay on a certified paycheck, beyond its hourly lines, that joins the
  # overtime regular rate (SPEC §5.2 step 4; CALCULATION_DESIGN.md §11.3).
  #
  # Documented default (CALCULATION_DESIGN.md O4): every bonus and taxable
  # addition on a certified paycheck is non-discretionary (29 CFR 778.208-
  # 778.210), because nothing yet lets staff mark one discretionary
  # (778.211). Its earning week isn't recorded either, so it is taken as
  # earned in the paycheck's one workweek (778.209(a)); a paycheck with more
  # than one workweek, overtime and an addition blocks at approval
  # (OvertimeWeek#additions_message, issue #1404). Counted: the bonus, custom earnings, taxable payroll
  # adjustments and service-charge wages. Left out: tips (29 CFR 531.60),
  # non-taxable additions such as reimbursements (778.217), holiday and PTO pay
  # (778.218-778.219), and recurring payroll fields: their amount can depend on
  # gross pay, which depends on the premium, so FinalGate blocks a paycheck
  # with overtime that carries one (§11.6). Negative amounts never lower the
  # regular rate.
  #
  # Both the calculation and FinalGate's rebuild read these from the paycheck,
  # so they always agree.
  module RegularRateAdditions
    module_function

    # [[source, BigDecimal dollars]] with a positive amount.
    def components(payroll_item)
      rows = [ [ "bonus", money(payroll_item.bonus) ] ]
      # Read as the paycheck pays them (PayrollEarningsRounding.line_amount), so
      # text such as "500abc" counts as the 500.00 it pays (round 2, fix 3;
      # input validation is issue #1407).
      Array(payroll_item.custom_earnings).each do |earning|
        amount = earning.is_a?(Hash) ? (earning["amount"] || earning[:amount]) : nil
        rows << [ "custom_earning", PayrollEarningsRounding.line_amount(amount) ]
      end
      payroll_item.active_payroll_adjustments.each do |adjustment|
        rows << [ "taxable_adjustment", money(adjustment["amount"]) ] if adjustment["treatment"] == "taxable_addition"
      end
      rows << [ "service_charge_wages", money(payroll_item.service_charge_wages) ]
      rows.select { |_source, amount| amount.positive? }
    end

    def total(payroll_item)
      components(payroll_item).sum(BigDecimal("0")) { |_source, amount| amount }
    end

    # Active taxable payroll-field entries (recurring additions) with an amount.
    def payroll_field_labels(payroll_item)
      payroll_item.payroll_field_entries_for_calculation
        .select { |entry| entry.active? && entry.tax_treatment == "taxable_addition" && entry.amount.to_d.positive? }
        .map { |entry| entry.label.presence || "Payroll field" }
    end

    def money(value)
      return BigDecimal("0") if value.blank?

      BigDecimal(value.to_s).round(2, BigDecimal::ROUND_HALF_UP)
    rescue ArgumentError, TypeError
      BigDecimal("0")
    end
  end
end
