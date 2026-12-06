# frozen_string_literal: true

require "date"

module Form941x
  # 26 USC 7503 filing-deadline calendar for Form 941-X statute clocks.
  #
  # A deadline that falls on a Saturday, Sunday, or legal holiday moves to the
  # next day that is none of those. "Legal holiday" covers every District of
  # Columbia legal holiday, so D.C. Emancipation Day (April 16) and
  # Inauguration Day move IRS deadlines nationwide alongside the federal
  # holidays in 5 USC 6103(a).
  #
  # Pure and algorithmic for every year from FIRST_YEAR on, independent of
  # BusinessCalendar::SUPPORTED_YEARS: statute clocks run years past the
  # payroll calendar's table.
  module StatutoryCalendar
    class UnsupportedYearError < ArgumentError; end

    # Martin Luther King, Jr. Day became a federal holiday in 1986.
    FIRST_YEAR = 1986
    EMANCIPATION_DAY_FIRST_YEAR = 2005
    JUNETEENTH_FIRST_YEAR = 2021

    Holiday = Data.define(:key, :name, :date, :actual_date)

    module_function

    # Observed holidays whose observed date falls in year. A Saturday holiday
    # is observed the Friday before (New Year's Day can move to December 31),
    # a Sunday holiday the Monday after.
    def holidays(year)
      ensure_supported!(year)
      ((year - 1)..(year + 1)).flat_map { |candidate| holidays_named_for(candidate) }
        .select { |holiday| holiday.date.year == year }
        .sort_by(&:date)
    end

    def holiday?(date)
      holidays(date.year).any? { |holiday| holiday.date == date }
    end

    def business_day?(date)
      !date.saturday? && !date.sunday? && !holiday?(date)
    end

    # 26 USC 7503: the deadline itself when it is a business day, otherwise
    # the next business day.
    def next_business_day(date)
      date += 1 until business_day?(date)
      date
    end

    def ensure_supported!(year)
      raise UnsupportedYearError, "Statutory holidays are computed from #{FIRST_YEAR} on" if year.to_i < FIRST_YEAR
    end

    def holidays_named_for(year)
      return [] if year < FIRST_YEAR

      list = [
        observed(:new_years_day, "New Year's Day", Date.new(year, 1, 1)),
        observed(:mlk_day, "Birthday of Martin Luther King, Jr.", nth_weekday(year, 1, 1, 3)),
        observed(:washingtons_birthday, "Washington's Birthday", nth_weekday(year, 2, 1, 3)),
        observed(:memorial_day, "Memorial Day", last_weekday(year, 5, 1)),
        observed(:independence_day, "Independence Day", Date.new(year, 7, 4)),
        observed(:labor_day, "Labor Day", nth_weekday(year, 9, 1, 1)),
        observed(:columbus_day, "Columbus Day", nth_weekday(year, 10, 1, 2)),
        observed(:veterans_day, "Veterans Day", Date.new(year, 11, 11)),
        observed(:thanksgiving_day, "Thanksgiving Day", nth_weekday(year, 11, 4, 4)),
        observed(:christmas_day, "Christmas Day", Date.new(year, 12, 25))
      ]
      if year >= EMANCIPATION_DAY_FIRST_YEAR
        list << observed(:dc_emancipation_day, "District of Columbia Emancipation Day", Date.new(year, 4, 16))
      end
      list << observed(:juneteenth, "Juneteenth National Independence Day", Date.new(year, 6, 19)) if year >= JUNETEENTH_FIRST_YEAR
      list << inauguration_day(year) if inauguration_year?(year)
      list
    end

    def observed(key, name, actual)
      date = if actual.saturday?
        actual - 1
      elsif actual.sunday?
        actual + 1
      else
        actual
      end
      Holiday.new(key: key, name: name, date: date, actual_date: actual)
    end

    # 5 USC 6103(c): January 20 of each fourth year after 1965, moved to
    # January 21 when it falls on a Sunday. A Saturday is already a weekend.
    def inauguration_day(year)
      actual = Date.new(year, 1, 20)
      Holiday.new(key: :inauguration_day, name: "Inauguration Day", date: actual.sunday? ? actual + 1 : actual,
        actual_date: actual)
    end

    def inauguration_year?(year)
      (year - 1937) % 4 == 0
    end

    def nth_weekday(year, month, wday, nth)
      first = Date.new(year, month, 1)
      first + ((wday - first.wday) % 7) + ((nth - 1) * 7)
    end

    def last_weekday(year, month, wday)
      last = Date.new(year, month, -1)
      last - ((last.wday - wday) % 7)
    end

    private_class_method :holidays_named_for, :observed, :inauguration_day, :inauguration_year?, :nth_weekday,
      :last_weekday
  end
end
