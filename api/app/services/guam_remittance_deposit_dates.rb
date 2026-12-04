# frozen_string_literal: true

class GuamRemittanceDepositDates
  # DRAFT only. Form 500 instructions (rev. 2/11), items 2 and 4:
  # https://www.govguamdocs.com/revtax/docs/F500winstructions_201102.pdf
  SOURCE_URL = "https://www.govguamdocs.com/revtax/docs/F500winstructions_201102.pdf"
  QUARTER_THRESHOLD = 2_500
  # Item 2 says "exceeds"; item 4 exempts "less than". Treat equality as a deposit.
  DEPOSIT_AT_THRESHOLD = true
  MONTHLY_LOOKBACK_LIMIT = 50_000
  MONTHLY_DUE_DAY = 15
  # Item 4 gives four quarters without dating them. Assume the federal July–June
  # window and use recorded W-1 withholding as the draft lookback tax base.
  LOOKBACK_END_MONTH = 6
  LOOKBACK_QUARTERS = 4
  LOOKBACK_TOTAL = :w1_total
  # Form 500 doesn't specify holiday handling or an extra three-business-day
  # window. Assume weekends and Guam holidays roll forward the listed due day.
  HOLIDAY_JURISDICTION = :guam
  SEMIWEEKLY_MINIMUM_BUSINESS_DAYS = nil
  # Item 4 mentions a new-employer exception without a rule we can verify.
  # No standalone next-day trigger is applied pending DRT confirmation.
  NEXT_DAY_RULE = :unconfirmed

  def initialize(as_of:, quarter_total:)
    @as_of = as_of
    @quarter_total = quarter_total
  end

  def deadline(payday)
    total = @quarter_total.call(payday.beginning_of_quarter)
    if total < QUARTER_THRESHOLD || (total == QUARTER_THRESHOLD && !DEPOSIT_AT_THRESHOLD)
      return { status: "may_pay_with_return" } if payday.end_of_quarter < @as_of

      return { status: "needs_quarter_total" }
    end

    if lookback_total(payday.year) <= MONTHLY_LOOKBACK_LIMIT
      due_on = RemittanceTaxDepositCalendar.monthly_due_on(payday, day: MONTHLY_DUE_DAY, jurisdiction: HOLIDAY_JURISDICTION)
      { status: "deposit_due", due_on:, rule: "monthly" }
    else
      due_on = RemittanceTaxDepositCalendar.semiweekly_due_on(payday, jurisdiction: HOLIDAY_JURISDICTION,
        minimum_business_days: SEMIWEEKLY_MINIMUM_BUSINESS_DAYS)
      { status: "deposit_due", due_on:, rule: "semiweekly" }
    end
  end

  private

  def lookback_total(year)
    @lookback_totals ||= {}
    @lookback_totals[year] ||= begin
      last_quarter = Date.new(year - 1, LOOKBACK_END_MONTH, 1).beginning_of_quarter
      LOOKBACK_QUARTERS.times.sum { |offset| @quarter_total.call(last_quarter << (3 * offset)) }
    end
  end
end
