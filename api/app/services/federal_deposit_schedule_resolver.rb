# frozen_string_literal: true

class FederalDepositScheduleResolver
  NEXT_DAY_THRESHOLD = 100_000
  SMALL_QUARTER_THRESHOLD = 2_500

  def initialize(determination:, previous_determination:, quarter_range:, liabilities:, previous_liabilities:, line12:,
    estimated_prior_line12: nil)
    @determination = determination
    @previous_determination = previous_determination
    @quarter_range = quarter_range
    @liabilities = liabilities
    @previous_liabilities = previous_liabilities
    @line12 = line12.to_d
    @estimated_prior_line12 = estimated_prior_line12
  end

  def call
    confirmed = !!@determination&.confirmed?
    previous_triggers, previous_negative_days = scan(@previous_liabilities, previous_year_schedule || "unknown_prior",
      recorded_trigger: @previous_determination&.reviewed_trigger)
    filed_prior_trigger = @determination.prior_year_trigger_on if confirmed
    carry_forward_on = [ filed_prior_trigger, previous_triggers.first ].compact.min
    carry_forward = carry_forward_on.present?
    unresolved_previous_trigger = @previous_determination&.next_day_trigger_on.present? && !carry_forward
    base_schedule = carry_forward ? "semiweekly" : @determination.schedule if confirmed && !unresolved_previous_trigger
    recorded_trigger = @determination&.next_day_trigger_on
    recorded_trigger = nil if recorded_trigger && recorded_trigger > @quarter_range.end

    unconfirmed_trigger = recorded_trigger if !confirmed && @quarter_range.cover?(recorded_trigger)
    triggers, negative_days = scan(@liabilities, base_schedule, recorded_trigger: confirmed ? recorded_trigger : nil)
    current_trigger = triggers.find { |date| @quarter_range.cover?(date) }
    effective_schedule = triggers.any? ? "semiweekly" : base_schedule
    needs_prior_line12 = @line12 >= SMALL_QUARTER_THRESHOLD && @line12 < NEXT_DAY_THRESHOLD &&
      prior_line12.nil? && @estimated_prior_line12 && @estimated_prior_line12 < SMALL_QUARTER_THRESHOLD && !current_trigger
    possible_negative_offset = negative_days.any? || (previous_negative_days.any? && !carry_forward)
    box = line16_box(effective_schedule, current_trigger, needs_prior_line12,
      confirmed && !unresolved_previous_trigger && !possible_negative_offset)
    {
      suggested_schedule: effective_schedule,
      confirmed: confirmed,
      next_day_trigger_on: (current_trigger || unconfirmed_trigger)&.iso8601,
      prior_year_carry_forward_on: carry_forward_on&.iso8601,
      prior_quarter_line12_required: !!needs_prior_line12,
      prior_year_trigger_needs_review: unresolved_previous_trigger,
      negative_deposit_period_needs_review: possible_negative_offset,
      line16_box: box,
      schedule_b_required: box == 3
    }
  end

  private

  def previous_year_schedule
    return unless @previous_determination&.confirmed?
    return "semiweekly" if @previous_determination.prior_year_trigger_on

    @previous_determination.schedule
  end

  def prior_line12
    prior_end = @quarter_range.begin - 1
    @determination&.filed_line12("#{prior_end.year}_q#{(prior_end.month + 2) / 3}")
  end

  def scan(liabilities, schedule, recorded_trigger:)
    dates = (liabilities.keys + [ recorded_trigger ].compact).uniq.sort
    triggers = []
    negative_days = []
    period_totals = Hash.new(0.to_d)
    positive_totals = Hash.new(0.to_d)
    dates.each do |date|
      period = deposit_period(date, schedule)
      amount = liabilities.fetch(date, 0).to_d
      period_totals[period] = [ period_totals[period] + amount, 0.to_d ].max
      positive_totals[period] += [ amount, 0.to_d ].max

      if date == recorded_trigger || period_totals[period] >= NEXT_DAY_THRESHOLD || amount >= NEXT_DAY_THRESHOLD
        triggers << date
        period_totals.clear
        positive_totals.clear
        schedule = "semiweekly" if schedule
      elsif positive_totals[period] >= NEXT_DAY_THRESHOLD
        negative_days << date
      end
    end
    [ triggers, negative_days ]
  end

  def deposit_period(date, schedule)
    case schedule
    when "monthly"
      [ date.year, date.month ]
    when "semiweekly", "unknown_prior"
      # A semiweekly period crossing a quarter boundary has two deposits.
      first_weekday = date.wday.in?(3..5) ? 3 : 6
      period = [ date - ((date.wday - first_weekday) % 7), date.year, (date.month + 2) / 3 ]
      # With no prior-year classification, count only dates sharing a deposit
      # period under both schedules.
      period << date.month if schedule == "unknown_prior"
      period
    else
      # Without the schedule, only one payday can independently hit $100,000.
      date
    end
  end

  def line16_box(schedule, current_trigger, needs_prior_line12, usable_evidence)
    return if @line12.negative?
    return 3 if current_trigger
    return unless usable_evidence && schedule && !needs_prior_line12

    small_quarter = @line12 < SMALL_QUARTER_THRESHOLD ||
      (prior_line12 && prior_line12 < SMALL_QUARTER_THRESHOLD && @line12 < NEXT_DAY_THRESHOLD)
    return 1 if small_quarter

    schedule == "monthly" ? 2 : 3
  end
end
