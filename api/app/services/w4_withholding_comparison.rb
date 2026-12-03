# frozen_string_literal: true

# Uses the payroll withholding calculator on the same taxable wage input for
# both elections. Step 4(c) is added separately, as in the payroll engine.
class W4WithholdingComparison
  def initialize(employee:, as_of:)
    @employee = employee
    @as_of = as_of
  end

  def call(candidate, required)
    candidate = candidate.to_h.symbolize_keys
    required = required.to_h.symbolize_keys
    return { "result" => "ambiguous", "points" => [] } if [ candidate, required ].any? { |values| values[:nonresident_alien] }

    left, right = [ candidate, required ].map { |values| calculator(values) }
    bounds = (breakpoints(left, candidate) + breakpoints(right, required) + [ 0.to_d ]).uniq.sort
    midpoints = bounds.each_cons(2).map { |lower, upper| (lower + upper) / 2 }
    wages = bounds + midpoints + recent_wages + [ bounds.last + [ bounds.last / 4, 1000 ].max ]
    points = wages.map { |wage| wage.to_d.round(2) }.uniq.sort.map do |wage|
      [ wage, withholding(left, candidate, wage), withholding(right, required, wage) ]
    end
    more = points.all? { |_, actual, floor| actual >= floor } && points.any? { |_, actual, floor| actual > floor }
    { "result" => more ? "more" : "ambiguous", "tax_year" => @as_of.year, "pay_frequency" => left.pay_frequency,
      "points" => points.map { |row| row.map { |number| number.to_d.to_s("F") } } }
  rescue AnnualTaxConfig::UnverifiedTaxYearError, ArgumentError, KeyError
    { "result" => "ambiguous", "points" => [] }
  end

  private

  def calculator(values)
    GuamTaxCalculatorV2.new(tax_year: @as_of.year, filing_status: values.fetch(:filing_status),
      pay_frequency: @employee.payroll_compensation_on(@as_of).pay_frequency,
      **values.slice(:allowances, :w4_step2_multiple_jobs, :w4_step4a_other_income, :w4_step4b_deductions,
        :w4_form_version, :withholding_exempt))
  end

  def recent_wages
    @employee.payroll_items.financially_reportable.joins(:pay_period)
      .merge(PayPeriod.reportable_committed.where(company_id: @employee.company_id, pay_date: ..@as_of))
      .order("pay_periods.pay_date DESC", id: :desc).limit(6).pluck(:fit_taxable_wages, :gross_pay)
      .map { |taxable, gross| taxable || gross || 0 }
  end

  def breakpoints(calculator, values)
    rules = calculator.rule_snapshot
    if calculator.worksheet_1a?
      filing = rules.fetch("worksheet_inputs").fetch("filings").first
      schedule = filing.fetch("schedules").fetch(values[:w4_step2_multiple_jobs] ? "step2" : "standard")
      deduction = filing.fetch("standard_deduction").to_d
      # The annual credit introduces a breakpoint where net withholding first becomes positive.
      credit = values[:w4_dependent_credit].to_d
      credit_points = schedule.filter_map do |band|
        rate = band.fetch("rate").to_d
        next unless rate.positive?

        point = band.fetch("excess_threshold").to_d + (credit - band.fetch("base_tax").to_d) / rate
        point if point >= band.fetch("min_income").to_d && (!band["max_income"] || point < band["max_income"].to_d)
      end
    else
      schedule = rules.fetch(values[:w4_step2_multiple_jobs] ? "step2_brackets" : "brackets")
      deduction = rules.fetch("standard_deduction").to_d
      credit_points = progressive_credit_point(schedule, values[:w4_dependent_credit].to_d)
    end
    adjustment = values[:w4_step4b_deductions].to_d - values[:w4_step4a_other_income].to_d
    adjustment += deduction unless values[:w4_step2_multiple_jobs]
    (schedule.map { |band| band.fetch("min_income").to_d } + credit_points).map do |annual|
      [ (annual + adjustment) / calculator.periods_per_year, 0.to_d ].max
    end
  end

  def progressive_credit_point(schedule, credit)
    tax_at_start = 0.to_d
    schedule.each do |band|
      minimum = band.fetch("min_income").to_d
      rate = band.fetch("rate").to_d
      next unless rate.positive?

      maximum = band["max_income"]&.to_d
      point = minimum + (credit - tax_at_start) / rate
      return [ point ] if point >= minimum && (!maximum || point <= maximum)

      tax_at_start += (maximum - minimum) * rate if maximum
    end
    []
  end

  def withholding(calculator, values, wage)
    return 0.to_d if values[:withholding_exempt]

    (calculator.calculate_withholding(wage, w4_dependent_credit: values[:w4_dependent_credit].to_d).to_d +
      values[:additional_withholding].to_d).round(2)
  end
end
