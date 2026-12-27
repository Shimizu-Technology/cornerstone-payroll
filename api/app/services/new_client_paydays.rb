# frozen_string_literal: true

# Paydays chosen in the New client form: how often the client pays, its first
# payday, and how many days after the pay period ends payday falls. They become
# an ordinary confirmed CompanyPaySchedule (and workweek), saved through
# CompanyPayScheduleChangeService in the same transaction as the client, so
# the client is saved with its paydays or not at all.
#
# The preview builds the same schedule without saving anything and asks
# PaydayRule for the paydays, the code that dates every real pay run
# (PayrollSubmissions::Catalog#next_scheduled_entry, PayPeriodReadiness), with
# the firm's weekend and holiday rule. No second schedule calculator.
#
# Only patterns with automatic dates are offered here: every week, every two
# weeks, and twice a month (the 1st-15th and the 16th-end of month). Monthly
# pay and "2nd and 4th Friday" stay on the Pay schedule page.
module NewClientPaydays
  class Invalid < StandardError; end

  FREQUENCIES = %w[weekly biweekly semimonthly].freeze
  PERIOD_LENGTH_DAYS = { "weekly" => 7, "biweekly" => 14 }.freeze
  PREVIEW_COUNT = 3
  NOTE = "Set when the client was added."

  Plan = Data.define(:effective_on, :schedule_attributes, :workweek_attributes, :frequency)

  module_function

  # Raises Invalid, in plain words, before anything is saved.
  def plan(raw)
    raw = raw.to_unsafe_h if raw.is_a?(ActionController::Parameters)
    raise Invalid, "Choose how often they're paid." unless raw.is_a?(Hash)

    raw = raw.with_indifferent_access
    frequency = raw[:frequency].to_s
    raise Invalid, "Choose how often they're paid." unless FREQUENCIES.include?(frequency)

    first_pay_date = parse_date(raw[:first_pay_date])
    offset = parse_offset(raw[:pay_date_offset_days])
    period_end = first_pay_date - offset
    period_start = period_start_for(frequency, period_end)

    schedule = {
      frequency: frequency,
      period_rule: frequency,
      period_start_weekday: (period_start.wday if PERIOD_LENGTH_DAYS.key?(frequency)),
      period_anchor_date: (period_start if frequency == "biweekly"),
      pay_date_rule: "days_after_period_end",
      pay_date_offset_days: offset,
      timezone: "Pacific/Guam",
      notes: NOTE
    }
    workweek = {
      starts_on_weekday: PERIOD_LENGTH_DAYS.key?(frequency) ? period_start.wday : 0,
      starts_at_minutes: 0,
      timezone: "Pacific/Guam",
      notes: NOTE
    }
    Plan.new(effective_on: period_start, schedule_attributes: schedule, workweek_attributes: workweek, frequency: frequency)
  end

  # The first paydays the schedule makes, with nothing saved. company is an
  # unsaved Company in the firm or the saved client; either way PaydayRule
  # reads the firm's weekend and holiday rule through CompanyFeatures (the
  # legacy profile built for an unsaved company holds the company itself).
  def preview(plan, company:, actor:)
    schedule = CompanyPaySchedule.new(plan.schedule_attributes.merge(
      company: company, effective_on: plan.effective_on, source: "operator_confirmed",
      confirmation_status: "confirmed", confirmed_by: actor, confirmed_at: Time.current
    ))
    unless schedule.valid?
      raise Invalid, schedule.errors.full_messages.to_sentence
    end

    paydays(schedule)
  end

  def paydays(schedule)
    ends = PaydayRule.period_ends(schedule, from: schedule.effective_on, to: schedule.effective_on + 100.days)
    ends.first(PREVIEW_COUNT).map do |period_end|
      decision = PaydayRule.decide_for(schedule, period_end)
      pay_on = PaydayRule.proposed_pay_date(schedule, period_end)
      {
        period_start: PaydayRule.period_start_for(schedule, period_end).iso8601,
        period_end: period_end.iso8601,
        pay_date: pay_on.iso8601,
        scheduled_on: schedule.scheduled_pay_date_for(period_end).iso8601,
        moved: decision&.moved? && decision.shifted? || false,
        needs_decision: decision&.needs_decision? || false,
        # A year the bank holiday calendar doesn't cover: the date is the
        # scheduled one, unchecked, and the reason says to check it by hand.
        calendar_unavailable: decision&.status == "calendar_unavailable",
        reason: decision&.reason
      }
    end
  end

  def summary(plan)
    weekday = Date::DAYNAMES[(plan.effective_on + (PERIOD_LENGTH_DAYS.fetch(plan.frequency, 0) - 1)).wday] if PERIOD_LENGTH_DAYS.key?(plan.frequency)
    offset = plan.schedule_attributes.fetch(:pay_date_offset_days)
    after = offset.zero? ? "on the day the pay period ends" : "#{offset} #{offset == 1 ? 'day' : 'days'} after the pay period ends"
    case plan.frequency
    when "weekly" then "Every week, pay periods ending #{weekday}, paid #{after}."
    when "biweekly" then "Every two weeks, pay periods ending every other #{weekday}, paid #{after}."
    else "Twice a month, for the 1st-15th and the 16th-end of the month, paid #{after}."
    end
  end

  def parse_date(value)
    raise Invalid, "Enter the first payday." if value.blank?

    Date.iso8601(value.to_s)
  rescue Date::Error
    raise Invalid, "Enter the first payday as a date."
  end

  def parse_offset(value)
    text = value.to_s.strip
    unless text.match?(/\A\d{1,2}\z/) && text.to_i <= CompanyPaySchedule::MAX_PAY_DATE_OFFSET_DAYS
      raise Invalid, "Payday must be 0 to #{CompanyPaySchedule::MAX_PAY_DATE_OFFSET_DAYS} days after the pay period ends (Guam law: within 7 days)."
    end

    text.to_i
  end

  def period_start_for(frequency, period_end)
    return period_end - (PERIOD_LENGTH_DAYS.fetch(frequency) - 1) if PERIOD_LENGTH_DAYS.key?(frequency)
    return period_end.change(day: 1) if period_end.day == 15
    return period_end.change(day: 16) if period_end == period_end.end_of_month

    raise Invalid, "For twice-a-month pay, a pay period ends on the 15th or the last day of the month. " \
      "Choose a first payday that many days after one of those dates."
  end
end
