# frozen_string_literal: true

class FederalDepositScheduleResolver
  NEXT_DAY_THRESHOLD = 100_000
  SMALL_QUARTER_THRESHOLD = 2_500

  def initialize(determination:, previous_determination:, quarter_range:, liabilities:, previous_liabilities:, line12:)
    @determination = determination
    @previous_determination = previous_determination
    @quarter_range = quarter_range
    @liabilities = liabilities
    @previous_liabilities = previous_liabilities
    @line12 = line12.to_d
  end

  def call
    base_schedule = @determination.schedule if @determination&.confirmed?
    previous_trigger = @previous_determination&.reviewed_trigger
    if @previous_determination&.confirmed? && @previous_determination.schedule == "monthly"
      previous_trigger ||= trigger_dates(@previous_liabilities, "monthly").first
    end
    base_schedule = "semiweekly" if previous_trigger && @previous_determination.schedule != "semiweekly"

    recorded_trigger = @determination&.reviewed_trigger
    recorded_trigger = nil if recorded_trigger && recorded_trigger > @quarter_range.end
    triggers = trigger_dates(@liabilities, base_schedule, recorded_trigger: recorded_trigger)
    current_trigger = triggers.find { |date| @quarter_range.cover?(date) }
    effective_schedule = triggers.any? ? "semiweekly" : base_schedule

    prior_end = @quarter_range.begin - 1
    prior_key = "#{prior_end.year}_q#{(prior_end.month + 2) / 3}"
    prior_line12 = @determination&.filed_line12(prior_key)
    box = line16_box(effective_schedule, current_trigger, prior_line12)
    {
      suggested_schedule: effective_schedule,
      confirmed: !!@determination&.confirmed?,
      next_day_trigger_on: current_trigger&.iso8601,
      line16_box: box,
      schedule_b_required: box == 3
    }
  end

  private

  def trigger_dates(liabilities, schedule, recorded_trigger: nil)
    dates = (liabilities.keys + [ recorded_trigger ].compact).uniq.sort
    triggers = []
    period_totals = Hash.new(0.to_d)
    dates.each do |date|
      period = deposit_period(date, schedule)
      period_totals[period] += liabilities.fetch(date, 0).to_d
      next unless date == recorded_trigger || period_totals[period] >= NEXT_DAY_THRESHOLD

      triggers << date
      period_totals.clear
      schedule = "semiweekly"
    end
    triggers
  end

  def deposit_period(date, schedule)
    case schedule
    when "monthly"
      [ date.year, date.month ]
    when "semiweekly"
      # A semiweekly period crossing a quarter boundary has two deposits.
      first_weekday = date.wday.in?(3..5) ? 3 : 6
      [ date - ((date.wday - first_weekday) % 7), date.year, (date.month + 2) / 3 ]
    else
      # Even without the schedule, one payday can independently hit $100,000.
      date
    end
  end

  def line16_box(schedule, current_trigger, prior_line12)
    return if @line12.negative?
    return 3 if current_trigger
    small_quarter = @line12 < SMALL_QUARTER_THRESHOLD ||
      (prior_line12 && prior_line12 < SMALL_QUARTER_THRESHOLD && @line12 < NEXT_DAY_THRESHOLD)
    return 1 if small_quarter && (schedule || quarter_cannot_hit_next_day_threshold?)
    return unless schedule

    schedule == "monthly" ? 2 : 3
  end
  # A small quarter can be displayed while evidence is pending when even the
  # sum of all positive pay-day amounts cannot reach the next-day threshold.
  def quarter_cannot_hit_next_day_threshold?
    @liabilities.sum(0.to_d) { |date, amount| @quarter_range.cover?(date) ? [ amount.to_d, 0.to_d ].max : 0 } < NEXT_DAY_THRESHOLD
  end
end
