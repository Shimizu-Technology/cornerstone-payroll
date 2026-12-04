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
  # Assume W-1 coverage begins at the earliest recorded payday in a committed
  # run or locked paycheck import. Earlier quarters need review, including
  # for employers who may qualify for DRT's unverified new-employer exception.
  HISTORY_START_BASIS = :pay_date
  # A lookback quarter with no committed run or locked import can't be told apart
  # from missing history, so it needs review rather than counting as $0.
  REQUIRE_RECORDED_LOOKBACK_QUARTERS = true
  # Form 500 doesn't specify holiday handling or an extra three-business-day
  # window. Assume weekends and Guam holidays roll forward the listed due day.
  HOLIDAY_JURISDICTION = :guam
  SEMIWEEKLY_MINIMUM_BUSINESS_DAYS = nil
  # Item 4 mentions a new-employer exception without a rule we can verify.
  # No standalone next-day trigger is applied pending DRT confirmation.
  NEXT_DAY_RULE = :unconfirmed

  def initialize(as_of:, quarter_total:, history_starts_on:, quarter_recorded:)
    @as_of = as_of
    @quarter_total = quarter_total
    @history_starts_on = history_starts_on
    @quarter_recorded = quarter_recorded
  end

  def deadline(payday)
    current_quarter = payday.beginning_of_quarter
    quarters = lookback_quarters(payday.year)
    return history_review("the current quarter") unless covered?(current_quarter)
    return history_review("the four-quarter lookback") unless covered?(quarters.last)
    if REQUIRE_RECORDED_LOOKBACK_QUARTERS && (gap = quarters.reverse.find { |quarter| !@quarter_recorded.call(quarter) })
      return { status: "needs_lookback_review",
               reason: "Payroll has no records for the lookback quarter starting #{gap.strftime('%b %-d, %Y')}." }
    end

    total = @quarter_total.call(current_quarter)
    if total < QUARTER_THRESHOLD || (total == QUARTER_THRESHOLD && !DEPOSIT_AT_THRESHOLD)
      return { status: "may_pay_with_return" } if payday.end_of_quarter < @as_of

      return { status: "needs_quarter_total" }
    end

    if lookback_total(payday.year, quarters) <= MONTHLY_LOOKBACK_LIMIT
      due_on = RemittanceTaxDepositCalendar.monthly_due_on(payday, day: MONTHLY_DUE_DAY, jurisdiction: HOLIDAY_JURISDICTION)
      { status: "deposit_due", due_on:, rule: "monthly" }
    else
      due_on = RemittanceTaxDepositCalendar.semiweekly_due_on(payday, jurisdiction: HOLIDAY_JURISDICTION,
        minimum_business_days: SEMIWEEKLY_MINIMUM_BUSINESS_DAYS)
      { status: "deposit_due", due_on:, rule: "semiweekly" }
    end
  end

  private

  def covered?(quarter)
    @history_starts_on && quarter >= @history_starts_on
  end

  def history_review(window)
    { status: "needs_lookback_review", reason: "Payroll records do not cover the start of #{window}." }
  end

  def lookback_quarters(year)
    last_quarter = Date.new(year - 1, LOOKBACK_END_MONTH, 1).beginning_of_quarter
    Array.new(LOOKBACK_QUARTERS) { |offset| last_quarter << (3 * offset) }
  end

  def lookback_total(year, quarters)
    @lookback_totals ||= {}
    @lookback_totals[year] ||= quarters.sum { |quarter| @quarter_total.call(quarter) }
  end
end
