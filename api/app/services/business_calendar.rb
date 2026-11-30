# frozen_string_literal: true

require "date"

# Plain Ruby business-day and legal-holiday calendar for federal, Guam,
# and IRS deposit (District of Columbia legal holiday) jurisdictions.
# See docs/contracts/C3_BUSINESS_CALENDAR.md for Contract C3.
class BusinessCalendar
  class Error < StandardError; end
  class UnsupportedYearError < Error; end
  class UnknownJurisdictionError < Error; end

  Holiday = Data.define(:key, :name, :date, :actual_date, :observed, :source) do
    def observed?
      observed
    end
  end

  JURISDICTIONS = %i[federal guam irs_deposit].freeze
  SUPPORTED_YEARS = [ 2026, 2027 ].freeze

  # Contract C3 stub: statutory holiday tables are populated in the implementation commit.
  HOLIDAYS_BY_YEAR_AND_JURISDICTION = SUPPORTED_YEARS.each_with_object({}) do |year, table|
    table[year] = JURISDICTIONS.each_with_object({}) do |jurisdiction, per_jurisdiction|
      per_jurisdiction[jurisdiction] = [].freeze
    end.freeze
  end.freeze
  private_constant :HOLIDAYS_BY_YEAR_AND_JURISDICTION

  class << self
    def jurisdictions
      JURISDICTIONS
    end

    def supported_years
      SUPPORTED_YEARS
    end

    def holidays_for(year, jurisdiction:)
      validate_year!(year)
      validate_jurisdiction!(jurisdiction)
      HOLIDAYS_BY_YEAR_AND_JURISDICTION.fetch(year).fetch(jurisdiction)
    end

    def holiday_on(date, jurisdiction:)
      validate_date!(date)
      validate_jurisdiction!(jurisdiction)
      holidays_for(date.year, jurisdiction: jurisdiction).find { |entry| entry.date == date }
    end

    def holiday?(date, jurisdiction:)
      !holiday_on(date, jurisdiction: jurisdiction).nil?
    end

    def business_day?(date, jurisdiction:)
      validate_date!(date)
      validate_jurisdiction!(jurisdiction)
      validate_year!(date.year)

      !weekend?(date) && !holiday?(date, jurisdiction: jurisdiction)
    end

    def add_business_days(date, n, jurisdiction:)
      validate_date!(date)
      validate_step_count!(n)
      validate_jurisdiction!(jurisdiction)
      validate_year!(date.year)

      return date if n.zero?

      step = n.positive? ? 1 : -1
      remaining = n.abs
      cursor = date

      while remaining.positive?
        cursor += step
        remaining -= 1 if business_day?(cursor, jurisdiction: jurisdiction)
      end

      cursor
    end

    private

    def weekend?(date)
      date.saturday? || date.sunday?
    end

    def validate_date!(date)
      return if date.is_a?(Date) && !date.is_a?(DateTime)

      raise ArgumentError, "date must be a Date (got #{date.class}); convert timestamps with PayrollBusinessClock.date_for"
    end

    def validate_year!(year)
      raise ArgumentError, "year must be an Integer (got #{year.class})" unless year.is_a?(Integer)
      return if SUPPORTED_YEARS.include?(year)

      raise UnsupportedYearError, "Unsupported calendar year #{year}; supported years: #{SUPPORTED_YEARS.join(', ')}"
    end

    def validate_jurisdiction!(jurisdiction)
      return if JURISDICTIONS.include?(jurisdiction)

      raise UnknownJurisdictionError, "Unknown jurisdiction #{jurisdiction.inspect}; expected one of: #{JURISDICTIONS.map(&:inspect).join(', ')}"
    end

    def validate_step_count!(n)
      return if n.is_a?(Integer)

      raise ArgumentError, "n must be an Integer (got #{n.class})"
    end
  end
end
