# frozen_string_literal: true

module FulfillmentSteps
  # Firm operational target date for one fulfillment step: payday plus the
  # step's due offset, in ChST calendar days. This is Cornerstone's own
  # handoff target, never a statutory tax deposit date.
  #
  # An offset of zero or less that lands on a weekend or Guam holiday moves to
  # the prior Guam business day, never earlier than the period end date. A
  # positive offset moves to the next Guam business day. Each day checked
  # outside BusinessCalendar::SUPPORTED_YEARS (before or after, including a
  # shift that crosses a year boundary) counts Monday to Friday as business
  # days and adds a warning, so the calculation never raises and never stops
  # a commit.
  class DueDateCalculator
    Result = Data.define(:due_on, :warnings)

    def self.call(pay_date:, end_date:, offset:)
      new.call(pay_date: pay_date, end_date: end_date, offset: offset)
    end

    def call(pay_date:, end_date:, offset:)
      return Result.new(due_on: nil, warnings: []) if pay_date.nil? || offset.nil?

      warnings = []
      candidate = pay_date + offset
      due_on = if offset <= 0
        # A payday before the period ends leaves no room; payday is the floor.
        floor = end_date ? [ end_date, pay_date ].min : nil
        shifted = prior_business_day(candidate, warnings)
        floor ? [ shifted, floor ].max : shifted
      else
        next_business_day(candidate, warnings)
      end
      if due_on && !BusinessCalendar::SUPPORTED_YEARS.include?(due_on.year)
        warnings << PayrollOperationalDeadlines.unsupported_year_warning(due_on.year)
      end
      Result.new(due_on: due_on, warnings: warnings.uniq)
    end

    private

    def prior_business_day(date, warnings)
      cursor = date
      cursor -= 1 until business_day?(cursor, warnings)
      cursor
    end

    def next_business_day(date, warnings)
      cursor = date
      cursor += 1 until business_day?(cursor, warnings)
      cursor
    end

    def business_day?(date, warnings)
      PayrollOperationalDeadlines.business_day?(date, warnings)
    end
  end
end
