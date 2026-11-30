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
    def initialize(key:, name:, date:, actual_date:, observed:, source:)
      super(
        key: key,
        name: name,
        date: date,
        actual_date: actual_date,
        observed: !!observed,
        source: source
      )
    end

    def observed?
      observed
    end
  end

  JURISDICTIONS = %i[federal guam irs_deposit].freeze
  SUPPORTED_YEARS = [ 2026, 2027 ].freeze

  def self.build_holiday(key:, name:, actual_date:, source:)
    observed_date =
      if actual_date.saturday?
        actual_date - 1
      elsif actual_date.sunday?
        actual_date + 1
      else
        actual_date
      end

    Holiday.new(
      key: key,
      name: name,
      date: observed_date,
      actual_date: actual_date,
      observed: observed_date != actual_date,
      source: source
    )
  end
  private_class_method :build_holiday

  def self.build_year_table(federal:, guam:, irs_deposit:)
    {
      federal: federal.sort_by(&:date).freeze,
      guam: guam.sort_by(&:date).freeze,
      irs_deposit: irs_deposit.sort_by(&:date).freeze
    }.freeze
  end
  private_class_method :build_year_table

  FEDERAL_2026 = [
    build_holiday(
      key: :new_years_day,
      name: "New Year's Day",
      actual_date: Date.new(2026, 1, 1),
      source: "5 U.S.C. § 6103(a) (New Year's Day, January 1)"
    ),
    build_holiday(
      key: :mlk_day,
      name: "Birthday of Martin Luther King, Jr.",
      actual_date: Date.new(2026, 1, 19),
      source: "5 U.S.C. § 6103(a) (third Monday of January)"
    ),
    build_holiday(
      key: :washingtons_birthday,
      name: "Washington's Birthday",
      actual_date: Date.new(2026, 2, 16),
      source: "5 U.S.C. § 6103(a) (third Monday of February)"
    ),
    build_holiday(
      key: :memorial_day,
      name: "Memorial Day",
      actual_date: Date.new(2026, 5, 25),
      source: "5 U.S.C. § 6103(a) (last Monday of May)"
    ),
    build_holiday(
      key: :juneteenth,
      name: "Juneteenth National Independence Day",
      actual_date: Date.new(2026, 6, 19),
      source: "5 U.S.C. § 6103(a) (June 19)"
    ),
    build_holiday(
      key: :independence_day,
      name: "Independence Day",
      actual_date: Date.new(2026, 7, 4),
      source: "5 U.S.C. § 6103(a), (b); OPM / E.O. 11582 (July 4 on Saturday, observed Friday July 3)"
    ),
    build_holiday(
      key: :labor_day,
      name: "Labor Day",
      actual_date: Date.new(2026, 9, 7),
      source: "5 U.S.C. § 6103(a) (first Monday of September)"
    ),
    build_holiday(
      key: :columbus_day,
      name: "Columbus Day",
      actual_date: Date.new(2026, 10, 12),
      source: "5 U.S.C. § 6103(a) (second Monday of October)"
    ),
    build_holiday(
      key: :veterans_day,
      name: "Veterans Day",
      actual_date: Date.new(2026, 11, 11),
      source: "5 U.S.C. § 6103(a) (November 11)"
    ),
    build_holiday(
      key: :thanksgiving_day,
      name: "Thanksgiving Day",
      actual_date: Date.new(2026, 11, 26),
      source: "5 U.S.C. § 6103(a) (fourth Thursday of November)"
    ),
    build_holiday(
      key: :christmas_day,
      name: "Christmas Day",
      actual_date: Date.new(2026, 12, 25),
      source: "5 U.S.C. § 6103(a) (December 25)"
    )
  ].freeze
  private_constant :FEDERAL_2026

  GUAM_2026 = [
    build_holiday(
      key: :new_years_day,
      name: "New Year's Day",
      actual_date: Date.new(2026, 1, 1),
      source: "1 GCA § 1000(a) (New Year's Day, January 1)"
    ),
    build_holiday(
      key: :mlk_day,
      name: "Martin Luther King, Jr. Day",
      actual_date: Date.new(2026, 1, 19),
      source: "1 GCA § 1000(a) (third Monday of January)"
    ),
    build_holiday(
      key: :guam_history_and_chamoru_heritage_day,
      name: "Guam History and CHamoru Heritage Day",
      actual_date: Date.new(2026, 3, 2),
      source: "1 GCA § 1000(a), as amended by P.L. 38-030 (first Monday of March)"
    ),
    build_holiday(
      key: :memorial_day,
      name: "Memorial Day",
      actual_date: Date.new(2026, 5, 25),
      source: "1 GCA § 1000(a) (last Monday of May)"
    ),
    build_holiday(
      key: :independence_day,
      name: "Independence Day",
      actual_date: Date.new(2026, 7, 4),
      source: "1 GCA § 1000(a), (b) (July 4 on Saturday, observed Friday July 3 following federal practice)"
    ),
    build_holiday(
      key: :liberation_day,
      name: "Liberation Day",
      actual_date: Date.new(2026, 7, 21),
      source: "1 GCA § 1000(a) (July 21)"
    ),
    build_holiday(
      key: :labor_day,
      name: "Labor Day",
      actual_date: Date.new(2026, 9, 7),
      source: "1 GCA § 1000(a) (first Monday of September)"
    ),
    build_holiday(
      key: :all_souls_day,
      name: "All Souls' Day",
      actual_date: Date.new(2026, 11, 2),
      source: "1 GCA § 1000(a) (November 2)"
    ),
    build_holiday(
      key: :veterans_day,
      name: "Veterans' Day",
      actual_date: Date.new(2026, 11, 11),
      source: "1 GCA § 1000(a) (November 11)"
    ),
    build_holiday(
      key: :thanksgiving_day,
      name: "Thanksgiving Day",
      actual_date: Date.new(2026, 11, 26),
      source: "1 GCA § 1000(a) (fourth Thursday of November)"
    ),
    build_holiday(
      key: :our_lady_of_camarin_day,
      name: "Our Lady of Camarin Day",
      actual_date: Date.new(2026, 12, 8),
      source: "1 GCA § 1000(a) (Santa Marian Kamalen, December 8)"
    ),
    build_holiday(
      key: :christmas_day,
      name: "Christmas Day",
      actual_date: Date.new(2026, 12, 25),
      source: "1 GCA § 1000(a) (December 25)"
    )
  ].freeze
  private_constant :GUAM_2026

  IRS_DEPOSIT_2026 = [
    build_holiday(
      key: :new_years_day,
      name: "New Year's Day",
      actual_date: Date.new(2026, 1, 1),
      source: "D.C. Code § 28-2701 (New Year's Day, January 1); IRC § 7503; 26 CFR § 301.7503-1(b); 26 CFR § 31.6302-1(c); IRS Publication 15 (2026)"
    ),
    build_holiday(
      key: :mlk_day,
      name: "Dr. Martin Luther King, Jr.'s Birthday",
      actual_date: Date.new(2026, 1, 19),
      source: "D.C. Code § 28-2701 (third Monday of January); IRC § 7503; 26 CFR § 301.7503-1(b); 26 CFR § 31.6302-1(c); IRS Publication 15 (2026)"
    ),
    build_holiday(
      key: :washingtons_birthday,
      name: "Washington's Birthday",
      actual_date: Date.new(2026, 2, 16),
      source: "D.C. Code § 28-2701 (third Monday of February); IRC § 7503; 26 CFR § 301.7503-1(b); 26 CFR § 31.6302-1(c); IRS Publication 15 (2026)"
    ),
    build_holiday(
      key: :dc_emancipation_day,
      name: "District of Columbia Emancipation Day",
      actual_date: Date.new(2026, 4, 16),
      source: "D.C. Code § 28-2701 (April 16); IRC § 7503; 26 CFR § 301.7503-1(b); 26 CFR § 31.6302-1(c); IRS Publication 15 (2026)"
    ),
    build_holiday(
      key: :memorial_day,
      name: "Memorial Day",
      actual_date: Date.new(2026, 5, 25),
      source: "D.C. Code § 28-2701 (last Monday of May); IRC § 7503; 26 CFR § 301.7503-1(b); 26 CFR § 31.6302-1(c); IRS Publication 15 (2026)"
    ),
    build_holiday(
      key: :juneteenth,
      name: "Juneteenth National Independence Day",
      actual_date: Date.new(2026, 6, 19),
      source: "D.C. Code § 28-2701 (June 19); IRC § 7503; 26 CFR § 301.7503-1(b); 26 CFR § 31.6302-1(c); IRS Publication 15 (2026)"
    ),
    build_holiday(
      key: :independence_day,
      name: "Independence Day",
      actual_date: Date.new(2026, 7, 4),
      source: "D.C. Code § 28-2701 (July 4 on Saturday, observed Friday July 3 under D.C. Code § 28-2701 weekend rule); IRC § 7503; 26 CFR § 301.7503-1(b); 26 CFR § 31.6302-1(c); IRS Publication 15 (2026)"
    ),
    build_holiday(
      key: :labor_day,
      name: "Labor Day",
      actual_date: Date.new(2026, 9, 7),
      source: "D.C. Code § 28-2701 (first Monday of September); IRC § 7503; 26 CFR § 301.7503-1(b); 26 CFR § 31.6302-1(c); IRS Publication 15 (2026)"
    ),
    build_holiday(
      key: :indigenous_peoples_day,
      name: "Indigenous Peoples' Day",
      actual_date: Date.new(2026, 10, 12),
      source: "D.C. Code § 28-2701 (second Monday of October); IRC § 7503; 26 CFR § 301.7503-1(b); 26 CFR § 31.6302-1(c); IRS Publication 15 (2026)"
    ),
    build_holiday(
      key: :veterans_day,
      name: "Veterans Day",
      actual_date: Date.new(2026, 11, 11),
      source: "D.C. Code § 28-2701 (November 11); IRC § 7503; 26 CFR § 301.7503-1(b); 26 CFR § 31.6302-1(c); IRS Publication 15 (2026)"
    ),
    build_holiday(
      key: :thanksgiving_day,
      name: "Thanksgiving Day",
      actual_date: Date.new(2026, 11, 26),
      source: "D.C. Code § 28-2701 (fourth Thursday of November); IRC § 7503; 26 CFR § 301.7503-1(b); 26 CFR § 31.6302-1(c); IRS Publication 15 (2026)"
    ),
    build_holiday(
      key: :christmas_day,
      name: "Christmas Day",
      actual_date: Date.new(2026, 12, 25),
      source: "D.C. Code § 28-2701 (December 25); IRC § 7503; 26 CFR § 301.7503-1(b); 26 CFR § 31.6302-1(c); IRS Publication 15 (2026)"
    )
  ].freeze
  private_constant :IRS_DEPOSIT_2026

  FEDERAL_2027 = [
    build_holiday(
      key: :new_years_day,
      name: "New Year's Day",
      actual_date: Date.new(2027, 1, 1),
      source: "5 U.S.C. § 6103(a) (New Year's Day, January 1)"
    ),
    build_holiday(
      key: :mlk_day,
      name: "Birthday of Martin Luther King, Jr.",
      actual_date: Date.new(2027, 1, 18),
      source: "5 U.S.C. § 6103(a) (third Monday of January)"
    ),
    build_holiday(
      key: :washingtons_birthday,
      name: "Washington's Birthday",
      actual_date: Date.new(2027, 2, 15),
      source: "5 U.S.C. § 6103(a) (third Monday of February)"
    ),
    build_holiday(
      key: :memorial_day,
      name: "Memorial Day",
      actual_date: Date.new(2027, 5, 31),
      source: "5 U.S.C. § 6103(a) (last Monday of May)"
    ),
    build_holiday(
      key: :juneteenth,
      name: "Juneteenth National Independence Day",
      actual_date: Date.new(2027, 6, 19),
      source: "5 U.S.C. § 6103(a), (b); OPM / E.O. 11582 (June 19 on Saturday, observed Friday June 18)"
    ),
    build_holiday(
      key: :independence_day,
      name: "Independence Day",
      actual_date: Date.new(2027, 7, 4),
      source: "5 U.S.C. § 6103(a), (b); OPM / E.O. 11582 (July 4 on Sunday, observed Monday July 5)"
    ),
    build_holiday(
      key: :labor_day,
      name: "Labor Day",
      actual_date: Date.new(2027, 9, 6),
      source: "5 U.S.C. § 6103(a) (first Monday of September)"
    ),
    build_holiday(
      key: :columbus_day,
      name: "Columbus Day",
      actual_date: Date.new(2027, 10, 11),
      source: "5 U.S.C. § 6103(a) (second Monday of October)"
    ),
    build_holiday(
      key: :veterans_day,
      name: "Veterans Day",
      actual_date: Date.new(2027, 11, 11),
      source: "5 U.S.C. § 6103(a) (November 11)"
    ),
    build_holiday(
      key: :thanksgiving_day,
      name: "Thanksgiving Day",
      actual_date: Date.new(2027, 11, 25),
      source: "5 U.S.C. § 6103(a) (fourth Thursday of November)"
    ),
    build_holiday(
      key: :christmas_day,
      name: "Christmas Day",
      actual_date: Date.new(2027, 12, 25),
      source: "5 U.S.C. § 6103(a), (b); OPM / E.O. 11582 (December 25 on Saturday, observed Friday December 24)"
    ),
    build_holiday(
      key: :new_years_day,
      name: "New Year's Day",
      actual_date: Date.new(2028, 1, 1),
      source: "5 U.S.C. § 6103(a), (b); OPM / E.O. 11582 (January 1, 2028 on Saturday, observed Friday December 31, 2027)"
    )
  ].freeze
  private_constant :FEDERAL_2027

  GUAM_2027 = [
    build_holiday(
      key: :new_years_day,
      name: "New Year's Day",
      actual_date: Date.new(2027, 1, 1),
      source: "1 GCA § 1000(a) (New Year's Day, January 1)"
    ),
    build_holiday(
      key: :mlk_day,
      name: "Martin Luther King, Jr. Day",
      actual_date: Date.new(2027, 1, 18),
      source: "1 GCA § 1000(a) (third Monday of January)"
    ),
    build_holiday(
      key: :guam_history_and_chamoru_heritage_day,
      name: "Guam History and CHamoru Heritage Day",
      actual_date: Date.new(2027, 3, 1),
      source: "1 GCA § 1000(a), as amended by P.L. 38-030 (first Monday of March)"
    ),
    build_holiday(
      key: :memorial_day,
      name: "Memorial Day",
      actual_date: Date.new(2027, 5, 31),
      source: "1 GCA § 1000(a) (last Monday of May)"
    ),
    build_holiday(
      key: :independence_day,
      name: "Independence Day",
      actual_date: Date.new(2027, 7, 4),
      source: "1 GCA § 1000(a), (b) (July 4 on Sunday, observed Monday July 5 following federal practice)"
    ),
    build_holiday(
      key: :liberation_day,
      name: "Liberation Day",
      actual_date: Date.new(2027, 7, 21),
      source: "1 GCA § 1000(a) (July 21)"
    ),
    build_holiday(
      key: :labor_day,
      name: "Labor Day",
      actual_date: Date.new(2027, 9, 6),
      source: "1 GCA § 1000(a) (first Monday of September)"
    ),
    build_holiday(
      key: :all_souls_day,
      name: "All Souls' Day",
      actual_date: Date.new(2027, 11, 2),
      source: "1 GCA § 1000(a) (November 2)"
    ),
    build_holiday(
      key: :veterans_day,
      name: "Veterans' Day",
      actual_date: Date.new(2027, 11, 11),
      source: "1 GCA § 1000(a) (November 11)"
    ),
    build_holiday(
      key: :thanksgiving_day,
      name: "Thanksgiving Day",
      actual_date: Date.new(2027, 11, 25),
      source: "1 GCA § 1000(a) (fourth Thursday of November)"
    ),
    build_holiday(
      key: :our_lady_of_camarin_day,
      name: "Our Lady of Camarin Day",
      actual_date: Date.new(2027, 12, 8),
      source: "1 GCA § 1000(a) (Santa Marian Kamalen, December 8)"
    ),
    build_holiday(
      key: :christmas_day,
      name: "Christmas Day",
      actual_date: Date.new(2027, 12, 25),
      source: "1 GCA § 1000(a), (b) (December 25 on Saturday, observed Friday December 24 following federal practice)"
    ),
    build_holiday(
      key: :new_years_day,
      name: "New Year's Day",
      actual_date: Date.new(2028, 1, 1),
      source: "1 GCA § 1000(a), (b) (January 1, 2028 on Saturday, observed Friday December 31, 2027 following federal practice)"
    )
  ].freeze
  private_constant :GUAM_2027

  IRS_DEPOSIT_2027 = [
    build_holiday(
      key: :new_years_day,
      name: "New Year's Day",
      actual_date: Date.new(2027, 1, 1),
      source: "D.C. Code § 28-2701 (New Year's Day, January 1); IRC § 7503; 26 CFR § 301.7503-1(b); 26 CFR § 31.6302-1(c)"
    ),
    build_holiday(
      key: :mlk_day,
      name: "Dr. Martin Luther King, Jr.'s Birthday",
      actual_date: Date.new(2027, 1, 18),
      source: "D.C. Code § 28-2701 (third Monday of January); IRC § 7503; 26 CFR § 301.7503-1(b); 26 CFR § 31.6302-1(c)"
    ),
    build_holiday(
      key: :washingtons_birthday,
      name: "Washington's Birthday",
      actual_date: Date.new(2027, 2, 15),
      source: "D.C. Code § 28-2701 (third Monday of February); IRC § 7503; 26 CFR § 301.7503-1(b); 26 CFR § 31.6302-1(c)"
    ),
    build_holiday(
      key: :dc_emancipation_day,
      name: "District of Columbia Emancipation Day",
      actual_date: Date.new(2027, 4, 16),
      source: "D.C. Code § 28-2701 (April 16); IRC § 7503; 26 CFR § 301.7503-1(b); 26 CFR § 31.6302-1(c)"
    ),
    build_holiday(
      key: :memorial_day,
      name: "Memorial Day",
      actual_date: Date.new(2027, 5, 31),
      source: "D.C. Code § 28-2701 (last Monday of May); IRC § 7503; 26 CFR § 301.7503-1(b); 26 CFR § 31.6302-1(c)"
    ),
    build_holiday(
      key: :juneteenth,
      name: "Juneteenth National Independence Day",
      actual_date: Date.new(2027, 6, 19),
      source: "D.C. Code § 28-2701 (June 19 on Saturday, observed Friday June 18 under D.C. Code § 28-2701 weekend rule); IRC § 7503; 26 CFR § 301.7503-1(b); 26 CFR § 31.6302-1(c)"
    ),
    build_holiday(
      key: :independence_day,
      name: "Independence Day",
      actual_date: Date.new(2027, 7, 4),
      source: "D.C. Code § 28-2701 (July 4 on Sunday, observed Monday July 5 under D.C. Code § 28-2701 weekend rule); IRC § 7503; 26 CFR § 301.7503-1(b); 26 CFR § 31.6302-1(c)"
    ),
    build_holiday(
      key: :labor_day,
      name: "Labor Day",
      actual_date: Date.new(2027, 9, 6),
      source: "D.C. Code § 28-2701 (first Monday of September); IRC § 7503; 26 CFR § 301.7503-1(b); 26 CFR § 31.6302-1(c)"
    ),
    build_holiday(
      key: :indigenous_peoples_day,
      name: "Indigenous Peoples' Day",
      actual_date: Date.new(2027, 10, 11),
      source: "D.C. Code § 28-2701 (second Monday of October); IRC § 7503; 26 CFR § 301.7503-1(b); 26 CFR § 31.6302-1(c)"
    ),
    build_holiday(
      key: :veterans_day,
      name: "Veterans Day",
      actual_date: Date.new(2027, 11, 11),
      source: "D.C. Code § 28-2701 (November 11); IRC § 7503; 26 CFR § 301.7503-1(b); 26 CFR § 31.6302-1(c)"
    ),
    build_holiday(
      key: :thanksgiving_day,
      name: "Thanksgiving Day",
      actual_date: Date.new(2027, 11, 25),
      source: "D.C. Code § 28-2701 (fourth Thursday of November); IRC § 7503; 26 CFR § 301.7503-1(b); 26 CFR § 31.6302-1(c)"
    ),
    build_holiday(
      key: :christmas_day,
      name: "Christmas Day",
      actual_date: Date.new(2027, 12, 25),
      source: "D.C. Code § 28-2701 (December 25 on Saturday, observed Friday December 24 under D.C. Code § 28-2701 weekend rule); IRC § 7503; 26 CFR § 301.7503-1(b); 26 CFR § 31.6302-1(c)"
    ),
    build_holiday(
      key: :new_years_day,
      name: "New Year's Day",
      actual_date: Date.new(2028, 1, 1),
      source: "D.C. Code § 28-2701 (January 1, 2028 on Saturday, observed Friday December 31, 2027 under D.C. Code § 28-2701 weekend rule); IRC § 7503; 26 CFR § 301.7503-1(b); 26 CFR § 31.6302-1(c)"
    )
  ].freeze
  private_constant :IRS_DEPOSIT_2027

  HOLIDAYS_BY_YEAR_AND_JURISDICTION = {
    2026 => build_year_table(federal: FEDERAL_2026, guam: GUAM_2026, irs_deposit: IRS_DEPOSIT_2026),
    2027 => build_year_table(federal: FEDERAL_2027, guam: GUAM_2027, irs_deposit: IRS_DEPOSIT_2027)
  }.freeze
  private_constant :HOLIDAYS_BY_YEAR_AND_JURISDICTION

  HOLIDAY_INDEX = HOLIDAYS_BY_YEAR_AND_JURISDICTION.transform_values do |by_jurisdiction|
    by_jurisdiction.transform_values do |entries|
      entries.each_with_object({}) { |entry, index| index[entry.date] = entry }.freeze
    end.freeze
  end.freeze
  private_constant :HOLIDAY_INDEX

  class << self
    def jurisdictions
      JURISDICTIONS
    end

    def supported_years
      SUPPORTED_YEARS
    end

    def holidays_for(year, jurisdiction:)
      validate_year_type!(year)
      validate_jurisdiction!(jurisdiction)
      validate_supported_year!(year)
      HOLIDAYS_BY_YEAR_AND_JURISDICTION.fetch(year).fetch(jurisdiction)
    end

    def holiday_on(date, jurisdiction:)
      validate_date!(date)
      validate_jurisdiction!(jurisdiction)
      validate_supported_year!(date.year)
      HOLIDAY_INDEX.fetch(date.year).fetch(jurisdiction)[date]
    end

    def holiday?(date, jurisdiction:)
      !holiday_on(date, jurisdiction: jurisdiction).nil?
    end

    def business_day?(date, jurisdiction:)
      validate_date!(date)
      validate_jurisdiction!(jurisdiction)
      validate_supported_year!(date.year)

      !weekend?(date) && !holiday?(date, jurisdiction: jurisdiction)
    end

    def add_business_days(date, n, jurisdiction:)
      validate_date!(date)
      validate_step_count!(n)
      validate_jurisdiction!(jurisdiction)
      validate_supported_year!(date.year)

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

    def validate_year_type!(year)
      return if year.is_a?(Integer)

      raise ArgumentError, "year must be an Integer (got #{year.class})"
    end

    def validate_supported_year!(year)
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
