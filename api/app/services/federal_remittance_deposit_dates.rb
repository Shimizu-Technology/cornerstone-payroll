# frozen_string_literal: true

class FederalRemittanceDepositDates
  # IRS Pub. 15 §11, "Deposits Due on Business Days Only": IRS deposit holidays
  # follow the legal holidays in D.C., not Guam-only holidays.
  JURISDICTION = :irs_deposit
  NEXT_DAY_THRESHOLD = FederalDepositScheduleResolver::NEXT_DAY_THRESHOLD
  # Pub. 15 §11, "Depositing on time": IRS gives an 8 p.m. Eastern cutoff
  # the preceding day for payments over $1 million and allows eligible
  # same-day payments. Use the prior IRS business day for advance scheduling.
  # https://www.irs.gov/publications/p15
  # https://download.eftps.gov/Financial_Institution_Handbook.pdf (Scheduling Payments)
  EFTPS_ADVANCE_HOUR = 20
  SMALL_QUARTER_THRESHOLD = FederalDepositScheduleResolver::SMALL_QUARTER_THRESHOLD

  def initialize(determination:, daily_liabilities:, as_of:, prior_year_trigger: false)
    @determination = determination
    @daily_liabilities = daily_liabilities
    @as_of = as_of
    @prior_year_trigger = prior_year_trigger
  end

  def deadline(payday)
    return { status: "needs_determination" } unless @determination&.confirmed?
    return { status: "needs_liability_review" } if unresolved_prior_year_trigger? ||
      daily_liabilities[payday].to_d <= 0 || negative_through?(payday)

    batch = deposit_batches.fetch(payday)
    if batch[:trigger_on]
      due_on = BusinessCalendar.add_business_days(batch.fetch(:trigger_on), 1, jurisdiction: JURISDICTION)
      return deposit_due(due_on, "next_business_day")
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
    deposit_due(due_on, schedule)
  end

  def next_day_trigger?
    return nil if @determination&.next_day_trigger_on && !@determination.confirmed?
    return nil if unresolved_prior_year_trigger? || daily_liabilities.any? { |_date, amount| amount.negative? }
    return false unless @determination&.confirmed?

    deposit_batches.any? { |_date, batch| batch[:trigger_on] }
  end

  private

  def unresolved_prior_year_trigger?
    @prior_year_trigger.nil? && !@determination&.prior_year_trigger_on
  end

  def daily_liabilities
    @daily ||= @daily_liabilities.respond_to?(:call) ? @daily_liabilities.call : @daily_liabilities
  end

  def deposit_due(due_on, rule)
    firm_target_on = BusinessCalendar.add_business_days(due_on, -1, jurisdiction: JURISDICTION)
    eastern = Time.find_zone!("America/New_York")
    cutoff = eastern.local(firm_target_on.year, firm_target_on.month, firm_target_on.day, EFTPS_ADVANCE_HOUR)
    { status: "deposit_due", due_on:, rule:, firm_target_on:, eftps_cutoff_chst: cutoff.in_time_zone("Pacific/Guam").iso8601 }
  rescue BusinessCalendar::UnsupportedYearError
    # The statutory date can be known even when the prior-year calendar isn't published.
    { status: "deposit_due", due_on:, rule: }
  end

  def deposit_batches
    @deposit_batches ||= begin
      recorded_trigger = @determination.reviewed_trigger
      schedule = @determination.prior_year_trigger_on || @prior_year_trigger ? "semiweekly" : @determination.schedule
      period = nil
      batch = nil
      days = (daily_liabilities.keys + [ recorded_trigger ].compact).uniq.sort
      days.each_with_object({}) do |date, batches|
        key = deposit_period(date, schedule)
        if key != period
          period = key
          batch = { schedule:, total: 0 }
        end
        batch[:total] += daily_liabilities.fetch(date, 0)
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
    daily_liabilities.any? { |date, amount| date <= payday.end_of_quarter && amount.negative? }
  end

  def may_pay_with_return?(payday)
    # Pub. 15 §11, "Payment with return", and Form 941 instructions, line 12.
    # A trigger anywhere in the quarter disqualifies the whole quarter.
    quarter = payday.beginning_of_quarter
    return false if deposit_batches.any? { |date, batch| date.beginning_of_quarter == quarter && batch[:trigger_on] }

    prior_total = filed_line12(quarter - 1)
    current_total = filed_line12(quarter)
    if current_total.nil? && payday.end_of_quarter < @as_of
      @quarter_totals ||= daily_liabilities.group_by { |date, _| date.beginning_of_quarter }
        .transform_values { |days| days.sum(&:last) }
      current_total = @quarter_totals.fetch(quarter)
    end
    [ prior_total, current_total ].compact.any? { |amount| amount >= 0 && amount < SMALL_QUARTER_THRESHOLD }
  end

  def filed_line12(date)
    @determination.filed_line12("#{date.year}_q#{(date.month + 2) / 3}")
  end
end
