# frozen_string_literal: true

class FederalRemittanceDepositDates
  # IRS Pub. 15 §11, "Deposits Due on Business Days Only": IRS deposit holidays
  # follow the legal holidays in D.C., not Guam-only holidays.
  JURISDICTION = :irs_deposit
  NEXT_DAY_THRESHOLD = FederalDepositScheduleResolver::NEXT_DAY_THRESHOLD
  SMALL_QUARTER_THRESHOLD = FederalDepositScheduleResolver::SMALL_QUARTER_THRESHOLD

  def initialize(determination:, daily_liabilities:, as_of:, prior_year_trigger: false)
    @determination = determination
    @daily = daily_liabilities
    @as_of = as_of
    @prior_year_trigger = prior_year_trigger
    @quarter_totals = daily_liabilities.group_by { |date, _| date.beginning_of_quarter }
      .transform_values { |days| days.sum(&:last) }
  end

  def deadline(payday)
    return { status: "needs_determination" } unless @determination&.confirmed?
    return { status: "needs_liability_review" } if @daily[payday].to_d <= 0 || negative_through?(payday)

    batch = deposit_batches.fetch(payday)
    if batch[:trigger_on]
      due_on = BusinessCalendar.add_business_days(batch.fetch(:trigger_on), 1, jurisdiction: JURISDICTION)
      return { status: "deposit_due", due_on:, rule: "next_business_day" }
    end
    return { status: "may_pay_with_return" } if may_pay_with_return?(payday)

    # Pub. 15 §11, "Monthly Deposit Schedule", "Semiweekly Deposit Schedule"
    # and "Deposits Due on Business Days Only".
    schedule = batch.fetch(:schedule)
    due_on = if schedule == "monthly"
      RemittanceTaxDepositCalendar.monthly_due_on(payday, day: 15, jurisdiction: JURISDICTION)
    else
      RemittanceTaxDepositCalendar.semiweekly_due_on(payday, jurisdiction: JURISDICTION, minimum_business_days: 3)
    end
    { status: "deposit_due", due_on:, rule: schedule }
  end

  def next_day_trigger?
    @determination&.confirmed? && !negative_through?(Date.new(@determination.tax_year, 12, 31)) &&
      deposit_batches.any? { |_date, batch| batch[:trigger_on] }
  end

  private

  def deposit_batches
    @deposit_batches ||= begin
      recorded_trigger = @determination.reviewed_trigger
      schedule = @determination.prior_year_trigger_on || @prior_year_trigger ? "semiweekly" : @determination.schedule
      period = nil
      batch = nil
      days = (@daily.keys + [ recorded_trigger ].compact).uniq.sort
      days.each_with_object({}) do |date, batches|
        key = deposit_period(date, schedule)
        if key != period
          period = key
          batch = { schedule:, total: 0 }
        end
        batch[:total] += @daily.fetch(date, 0)
        batches[date] = batch

        # Pub. 15 §11, "$100,000 Next-Day Deposit Rule": the whole batch is
        # due the next business day. Start a fresh batch and use semiweekly
        # after the trigger, even if the employer began the year monthly.
        if date == recorded_trigger || batch[:total] >= NEXT_DAY_THRESHOLD
          batch[:trigger_on] = date
          period = nil
          schedule = "semiweekly"
        end
      end
    end
  end

  def deposit_period(date, schedule)
    return date.beginning_of_month if schedule == "monthly"

    # Pub. 15 §11, "Semiweekly Deposit Schedule": split a period at the end
    # of a return quarter without changing its normal due weekday.
    [ RemittanceTaxDepositCalendar.semiweekly_period_end(date), date.beginning_of_quarter ]
  end

  def negative_through?(payday)
    # Credit/correction offsets can affect the trigger and carry-forward.
    # Leave those cases for review instead of assuming an offset is lawful.
    @daily.any? { |date, amount| date <= payday.end_of_quarter && amount.negative? }
  end

  def may_pay_with_return?(payday)
    # Pub. 15 §11, "Payment with return", and Form 941 instructions, line 12.
    # A trigger anywhere in the quarter disqualifies the whole quarter.
    quarter = payday.beginning_of_quarter
    return false if deposit_batches.any? { |date, batch| date.beginning_of_quarter == quarter && batch[:trigger_on] }

    prior_total = filed_line12(quarter - 1)
    current_total = filed_line12(quarter)
    current_total ||= @quarter_totals.fetch(quarter) if payday.end_of_quarter < @as_of
    [ prior_total, current_total ].compact.any? { |amount| amount >= 0 && amount < SMALL_QUARTER_THRESHOLD }
  end

  def filed_line12(date)
    @determination.filed_line12("#{date.year}_q#{(date.month + 2) / 3}")
  end
end
