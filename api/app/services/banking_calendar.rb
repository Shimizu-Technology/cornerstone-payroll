# frozen_string_literal: true

require "date"

# Bank closure days for paydays, computed by rule for each supported year.
#
# Federal Reserve Banks (FedACH) close on the federal holidays with their own
# weekend rule: "For holidays falling on Saturday, Federal Reserve Banks and
# Branches will be open the preceding Friday. For holidays falling on Sunday,
# Federal Reserve Banks and Branches will be closed the following Monday."
# (https://www.frbservices.org/about/holiday-schedules). That differs from
# BusinessCalendar's :federal (OPM) calendar, which closes the Friday before a
# Saturday holiday, so paydays never use :federal.
#
# Calendars:
#   "fed_only"     - weekends plus Federal Reserve holidays.
#   "fed_and_guam" - also Guam legal holidays under 1 GCA § 1000(a), observed
#                    under § 1000(b) (Saturday -> Friday, Sunday -> Monday),
#                    including Good Friday (computed from Easter).
#                    The union never pays later than either calendar alone.
#
# Ad hoc holidays (a Governor's proclamation under 1 GCA § 1000(c), such as
# Inauguration Day on Monday, January 4, 2027) aren't known in advance and
# aren't included. Years outside SUPPORTED_YEARS raise
# BusinessCalendar::UnsupportedYearError instead of reading as open.
class BankingCalendar
  CALENDARS = %w[fed_and_guam fed_only].freeze
  DEFAULT_CALENDAR = "fed_and_guam"
  # Guam's holiday list matches 1 GCA § 1000(a) as amended by P.L. 38-030
  # (2025); Juneteenth is a Federal Reserve holiday from 2021. 2025 is
  # included so a January 2026 payday can step back into December 2025.
  # Extend the range only after re-reading both lists.
  SUPPORTED_YEARS = (2025..2045).freeze

  FED_SOURCE = "Federal Reserve holiday schedule (frbservices.org): Saturday holidays open the Friday before; Sunday holidays close the Monday after"
  GUAM_SOURCE = "1 GCA § 1000(a)–(b) (as amended by P.L. 38-030): Saturday holidays observed Friday, Sunday holidays observed Monday; Good Friday from Easter"

  class << self
    def calendars
      CALENDARS
    end

    def supported_years
      SUPPORTED_YEARS
    end

    # Closures whose observed date falls in the year, sorted by date. On
    # fed_and_guam a day both close on lists the Federal Reserve entry.
    def closures_for(year, calendar:)
      validate_calendar!(calendar)
      validate_year!(year)
      index_for(year, calendar).values.sort_by(&:date)
    end

    def closure_on(date, calendar:)
      validate_date!(date)
      validate_calendar!(calendar)
      validate_year!(date.year)
      index_for(date.year, calendar)[date]
    end

    def business_day?(date, calendar:)
      closure = closure_on(date, calendar: calendar)
      !weekend?(date) && closure.nil?
    end

    def previous_business_day(date, calendar:)
      step_to_business_day(date, -1, calendar)
    end

    def next_business_day(date, calendar:)
      step_to_business_day(date, 1, calendar)
    end

    # The reason a day isn't a business day, or nil if it is one.
    def closure_reason(date, calendar:)
      validate_date!(date)
      holiday = closure_on(date, calendar: calendar)
      return holiday.observed? ? "#{holiday.name} (observed)" : holiday.name if holiday
      return date.strftime("%A") if weekend?(date)

      nil
    end

    def federal_reserve_holidays(year)
      validate_year!(year)
      observed_in(year) { |y| federal_reserve_actual(y) }.filter_map do |actual, key, name|
        next if actual.saturday?

        date = actual.sunday? ? actual + 1 : actual
        BusinessCalendar::Holiday.new(key: key, name: name, date: date, actual_date: actual,
          observed: date != actual, source: FED_SOURCE)
      end.select { |holiday| holiday.date.year == year }.sort_by(&:date)
    end

    def guam_holidays(year)
      validate_year!(year)
      observed_in(year) { |y| guam_actual(y) }.map do |actual, key, name|
        date = if actual.saturday? then actual - 1
        elsif actual.sunday? then actual + 1
        else actual
        end
        BusinessCalendar::Holiday.new(key: key, name: name, date: date, actual_date: actual,
          observed: date != actual, source: GUAM_SOURCE)
      end.select { |holiday| holiday.date.year == year }.sort_by(&:date)
    end

    private

    def index_for(year, calendar)
      @indexes ||= {}
      @indexes[[ year, calendar ]] ||= begin
        index = {}
        federal_reserve_holidays(year).each { |holiday| index[holiday.date] ||= holiday }
        guam_holidays(year).each { |holiday| index[holiday.date] ||= holiday } if calendar == "fed_and_guam"
        index.freeze
      end
    end

    # Actual dates from the year before through the year after, so a
    # January 1 observed on December 31 lands in the right year.
    def observed_in(year, &block)
      ((year - 1)..(year + 1)).flat_map(&block)
    end

    def federal_reserve_actual(year)
      [
        [ Date.new(year, 1, 1), :new_years_day, "New Year's Day" ],
        [ nth_weekday(year, 1, 1, 3), :mlk_day, "Birthday of Martin Luther King, Jr." ],
        [ nth_weekday(year, 2, 1, 3), :washingtons_birthday, "Washington's Birthday" ],
        [ last_weekday(year, 5, 1), :memorial_day, "Memorial Day" ],
        [ Date.new(year, 6, 19), :juneteenth, "Juneteenth National Independence Day" ],
        [ Date.new(year, 7, 4), :independence_day, "Independence Day" ],
        [ nth_weekday(year, 9, 1, 1), :labor_day, "Labor Day" ],
        [ nth_weekday(year, 10, 1, 2), :columbus_day, "Columbus Day" ],
        [ Date.new(year, 11, 11), :veterans_day, "Veterans Day" ],
        [ nth_weekday(year, 11, 4, 4), :thanksgiving_day, "Thanksgiving Day" ],
        [ Date.new(year, 12, 25), :christmas_day, "Christmas Day" ]
      ]
    end

    def guam_actual(year)
      [
        [ Date.new(year, 1, 1), :new_years_day, "New Year's Day" ],
        [ nth_weekday(year, 1, 1, 3), :mlk_day, "Martin Luther King, Jr. Day" ],
        [ nth_weekday(year, 3, 1, 1), :guam_history_and_chamoru_heritage_day, "Guam History and CHamoru Heritage Day" ],
        [ easter_sunday(year) - 2, :good_friday, "Good Friday" ],
        [ last_weekday(year, 5, 1), :memorial_day, "Memorial Day" ],
        [ Date.new(year, 7, 4), :independence_day, "Independence Day" ],
        [ Date.new(year, 7, 21), :liberation_day, "Liberation Day" ],
        [ nth_weekday(year, 9, 1, 1), :labor_day, "Labor Day" ],
        [ Date.new(year, 11, 2), :all_souls_day, "All Souls' Day" ],
        [ Date.new(year, 11, 11), :veterans_day, "Veterans' Day" ],
        [ nth_weekday(year, 11, 4, 4), :thanksgiving_day, "Thanksgiving Day" ],
        [ Date.new(year, 12, 8), :our_lady_of_camarin_day, "Our Lady of Camarin Day" ],
        [ Date.new(year, 12, 25), :christmas_day, "Christmas Day" ]
      ]
    end

    # Western (Gregorian) Easter, by the anonymous Gregorian algorithm
    # (Meeus/Jones/Butcher).
    def easter_sunday(year)
      a = year % 19
      b, c = year.divmod(100)
      d, e = b.divmod(4)
      f = (b + 8) / 25
      g = (b - f + 1) / 3
      h = ((19 * a) + b - d - g + 15) % 30
      i, k = c.divmod(4)
      l = (32 + (2 * e) + (2 * i) - h - k) % 7
      m = (a + (11 * h) + (22 * l)) / 451
      month, day = (h + l - (7 * m) + 114).divmod(31)
      Date.new(year, month, day + 1)
    end

    # wday: 0 = Sunday … 6 = Saturday.
    def nth_weekday(year, month, wday, nth)
      first = Date.new(year, month, 1)
      first + ((wday - first.wday) % 7) + ((nth - 1) * 7)
    end

    def last_weekday(year, month, wday)
      last = Date.new(year, month, -1)
      last - ((last.wday - wday) % 7)
    end

    def step_to_business_day(date, step, calendar)
      validate_date!(date)
      validate_calendar!(calendar)
      cursor = date + step
      cursor += step until business_day?(cursor, calendar: calendar)
      cursor
    end

    def weekend?(date)
      date.saturday? || date.sunday?
    end

    def validate_date!(date)
      return if date.is_a?(Date) && !date.is_a?(DateTime)

      raise ArgumentError, "date must be a Date (got #{date.class})"
    end

    def validate_calendar!(calendar)
      return if CALENDARS.include?(calendar)

      raise ArgumentError, "Unknown payday calendar #{calendar.inspect}; expected one of: #{CALENDARS.join(', ')}"
    end

    def validate_year!(year)
      raise ArgumentError, "year must be an Integer (got #{year.class})" unless year.is_a?(Integer)
      return if SUPPORTED_YEARS.cover?(year)

      raise BusinessCalendar::UnsupportedYearError,
        "The payday bank calendar covers #{SUPPORTED_YEARS.min}–#{SUPPORTED_YEARS.max}; #{year} isn't supported. Check this pay date by hand."
    end
  end
end
