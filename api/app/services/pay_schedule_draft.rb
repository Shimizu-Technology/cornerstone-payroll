# frozen_string_literal: true

# The schedule that saving the Pay schedule form would make, to preview its
# paydays. It starts as a copy of the saved schedule the save would close and
# takes the fields the form sent, so a schedule field added later counts here
# without anyone remembering it. Never saved, or even added to the company.
class PayScheduleDraft
  # A box whose value can't be used. field is the box it belongs to.
  class Invalid < StandardError
    attr_reader :field

    def initialize(field, message)
      @field = field
      super(message)
    end
  end

  # What the form leaves out when its rules don't use them, and a save then
  # stores as blank. Left out here, they are blank too, not the saved value.
  BLANK_UNLESS_SENT = %i[period_start_weekday period_anchor_date semimonthly_weekday semimonthly_first_ordinal
    semimonthly_second_ordinal pay_date_offset_days].freeze
  EXCEPTION_FIELDS = %i[payday_exception_reason payday_exception_ends_on].freeze
  # A save past the 7-day limit needs a reason before it goes through. Until
  # one is typed, the preview shows the paydays that save would make.
  REASON_NOT_TYPED = "Reason not entered yet"

  def self.build(...) = new(...).build

  def initialize(company:, actor:, effective_on:, attributes:)
    @company = company
    @actor = actor
    @effective_on = effective_on
    @attributes = attributes.to_h.symbolize_keys
  end

  def build
    draft = saved ? saved.dup : CompanyPaySchedule.new(company_id: @company.id)
    draft.assign_attributes(BLANK_UNLESS_SENT.index_with(nil))
    draft.assign_attributes(@attributes.except(:pay_date_offset_days, :time_tracking_cutoff_days, *EXCEPTION_FIELDS))
    draft.assign_attributes(effective_on: @effective_on, ends_on: nil, pay_date_offset_days: offset_days(draft))
    draft.time_tracking_cutoff_days = cutoff_days if @attributes.key?(:time_tracking_cutoff_days)
    draft.assign_attributes(exception_attributes(draft))
    draft
  end

  private

  def saved
    return @saved if defined?(@saved)

    @saved = CompanyPaySchedule.find_by(company_id: @company.id, ends_on: nil)
  end

  def offset_days(draft)
    return unless draft.pay_date_rule == "days_after_period_end"

    raw = @attributes[:pay_date_offset_days]
    raise Invalid.new(:pay_date_offset_days, "Enter how many days after the pay period ends people are paid.") if raw.to_s.strip.empty?

    min = aire? ? CompanyPaySchedule::MIN_AIRE_PAY_DATE_OFFSET_DAYS : 0
    max = @actor&.super_admin? ? CompanyPaySchedule::MAX_EXCEPTION_OFFSET_DAYS : CompanyPaySchedule::MAX_PAY_DATE_OFFSET_DAYS
    whole_days(raw, min..max) ||
      raise(Invalid.new(:pay_date_offset_days, "Enter a whole number of days from #{min} to #{max}."))
  end

  def cutoff_days
    max = CompanyPaySchedule::MAX_TIME_TRACKING_CUTOFF_DAYS
    whole_days(@attributes[:time_tracking_cutoff_days], 0..max) ||
      raise(Invalid.new(:time_tracking_cutoff_days, "Enter a whole number of days from 0 to #{max}."))
  end

  def whole_days(raw, range)
    text = raw.to_s.strip
    days = text.match?(/\A\d{1,3}\z/) ? text.to_i : nil
    days if range.cover?(days || -1)
  end

  # As CompanyPayScheduleChangeService: an exception is kept only for a payday
  # past the limit, and an end date left blank means it has none.
  def exception_attributes(draft)
    return EXCEPTION_FIELDS.index_with(nil) unless draft.payday_exception?

    reason = @attributes[:payday_exception_reason].to_s.strip.presence || draft.payday_exception_reason.presence || REASON_NOT_TYPED
    { payday_exception_reason: reason,
      payday_exception_ends_on: @attributes.key?(:payday_exception_ends_on) ? exception_end_date : draft.payday_exception_ends_on }
  end

  def exception_end_date
    raw = @attributes[:payday_exception_ends_on].presence
    return unless raw

    date = Date.iso8601(raw.to_s)
    return date if date >= @effective_on

    raise Invalid.new(:payday_exception_ends_on, "Choose a date on or after the day this schedule starts.")
  rescue Date::Error
    raise Invalid.new(:payday_exception_ends_on, "Enter a valid date, or leave it blank.")
  end

  def aire?
    @company.time_tracking_sources.active.exists?(source_type: "aire_services")
  end
end
