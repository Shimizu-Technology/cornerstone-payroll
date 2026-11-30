# frozen_string_literal: true

require "spec_helper"
require_relative "../../app/services/business_calendar"

RSpec.describe BusinessCalendar do
  describe "2026 holiday schedules" do
    it "lists every 2026 federal legal public holiday under 5 U.S.C. 6103 with weekend observance" do
      expected = [
        [ :new_years_day, Date.new(2026, 1, 1), Date.new(2026, 1, 1), false ],
        [ :mlk_day, Date.new(2026, 1, 19), Date.new(2026, 1, 19), false ],
        [ :washingtons_birthday, Date.new(2026, 2, 16), Date.new(2026, 2, 16), false ],
        [ :memorial_day, Date.new(2026, 5, 25), Date.new(2026, 5, 25), false ],
        [ :juneteenth, Date.new(2026, 6, 19), Date.new(2026, 6, 19), false ],
        [ :independence_day, Date.new(2026, 7, 3), Date.new(2026, 7, 4), true ],
        [ :labor_day, Date.new(2026, 9, 7), Date.new(2026, 9, 7), false ],
        [ :columbus_day, Date.new(2026, 10, 12), Date.new(2026, 10, 12), false ],
        [ :veterans_day, Date.new(2026, 11, 11), Date.new(2026, 11, 11), false ],
        [ :thanksgiving_day, Date.new(2026, 11, 26), Date.new(2026, 11, 26), false ],
        [ :christmas_day, Date.new(2026, 12, 25), Date.new(2026, 12, 25), false ]
      ]

      holidays = described_class.holidays_for(2026, jurisdiction: :federal)

      expect(holidays.map { |h| [ h.key, h.date, h.actual_date, h.observed? ] }).to eq(expected)
      holidays.each do |entry|
        expect(entry.source).to include("5 U.S.C. § 6103")
        expect(described_class.holiday?(entry.date, jurisdiction: :federal)).to be(true)
        expect(described_class.business_day?(entry.date, jurisdiction: :federal)).to be(false)
        expect(described_class.holiday_on(entry.date, jurisdiction: :federal)).to eq(entry)
      end
    end

    it "lists every 2026 Guam legal holiday under 1 GCA 1000 with weekend observance" do
      expected = [
        [ :new_years_day, Date.new(2026, 1, 1), Date.new(2026, 1, 1), false ],
        [ :mlk_day, Date.new(2026, 1, 19), Date.new(2026, 1, 19), false ],
        [ :guam_history_and_chamoru_heritage_day, Date.new(2026, 3, 2), Date.new(2026, 3, 2), false ],
        [ :memorial_day, Date.new(2026, 5, 25), Date.new(2026, 5, 25), false ],
        [ :independence_day, Date.new(2026, 7, 3), Date.new(2026, 7, 4), true ],
        [ :liberation_day, Date.new(2026, 7, 21), Date.new(2026, 7, 21), false ],
        [ :labor_day, Date.new(2026, 9, 7), Date.new(2026, 9, 7), false ],
        [ :all_souls_day, Date.new(2026, 11, 2), Date.new(2026, 11, 2), false ],
        [ :veterans_day, Date.new(2026, 11, 11), Date.new(2026, 11, 11), false ],
        [ :thanksgiving_day, Date.new(2026, 11, 26), Date.new(2026, 11, 26), false ],
        [ :our_lady_of_camarin_day, Date.new(2026, 12, 8), Date.new(2026, 12, 8), false ],
        [ :christmas_day, Date.new(2026, 12, 25), Date.new(2026, 12, 25), false ]
      ]

      holidays = described_class.holidays_for(2026, jurisdiction: :guam)

      expect(holidays.map { |h| [ h.key, h.date, h.actual_date, h.observed? ] }).to eq(expected)
      holidays.each do |entry|
        expect(entry.source).to include("1 GCA § 1000")
        expect(described_class.holiday?(entry.date, jurisdiction: :guam)).to be(true)
        expect(described_class.business_day?(entry.date, jurisdiction: :guam)).to be(false)
      end
    end

    it "lists every 2026 IRS deposit legal holiday (dates, DC names, and statutory citations) against IRS Pub 15" do
      expected = [
        [ :new_years_day, "New Year's Day", Date.new(2026, 1, 1), Date.new(2026, 1, 1), false ],
        [ :mlk_day, "Dr. Martin Luther King, Jr.'s Birthday", Date.new(2026, 1, 19), Date.new(2026, 1, 19), false ],
        [ :washingtons_birthday, "Washington's Birthday", Date.new(2026, 2, 16), Date.new(2026, 2, 16), false ],
        [ :dc_emancipation_day, "District of Columbia Emancipation Day", Date.new(2026, 4, 16), Date.new(2026, 4, 16), false ],
        [ :memorial_day, "Memorial Day", Date.new(2026, 5, 25), Date.new(2026, 5, 25), false ],
        [ :juneteenth, "Juneteenth National Independence Day", Date.new(2026, 6, 19), Date.new(2026, 6, 19), false ],
        [ :independence_day, "Independence Day", Date.new(2026, 7, 3), Date.new(2026, 7, 4), true ],
        [ :labor_day, "Labor Day", Date.new(2026, 9, 7), Date.new(2026, 9, 7), false ],
        [ :indigenous_peoples_day, "Indigenous Peoples' Day", Date.new(2026, 10, 12), Date.new(2026, 10, 12), false ],
        [ :veterans_day, "Veterans Day", Date.new(2026, 11, 11), Date.new(2026, 11, 11), false ],
        [ :thanksgiving_day, "Thanksgiving Day", Date.new(2026, 11, 26), Date.new(2026, 11, 26), false ],
        [ :christmas_day, "Christmas Day", Date.new(2026, 12, 25), Date.new(2026, 12, 25), false ]
      ]

      holidays = described_class.holidays_for(2026, jurisdiction: :irs_deposit)

      expect(holidays.map { |h| [ h.key, h.name, h.date, h.actual_date, h.observed? ] }).to eq(expected)
      holidays.each do |entry|
        expect(entry.source).to include(
          "D.C. Code § 28-2701",
          "IRC § 7503",
          "26 CFR § 301.7503-1(b)",
          "26 CFR § 31.6302-1(c)",
          "IRS Publication 15"
        )
        expect(entry.source).not_to include("5 U.S.C.", "E.O. 11582")
        expect(described_class.holiday?(entry.date, jurisdiction: :irs_deposit)).to be(true)
        expect(described_class.business_day?(entry.date, jurisdiction: :irs_deposit)).to be(false)
        expect(described_class.holiday_on(entry.date, jurisdiction: :irs_deposit)).to eq(entry)
      end

      expect(described_class.holiday?(Date.new(2026, 4, 16), jurisdiction: :federal)).to be(false)
      expect(described_class.business_day?(Date.new(2026, 4, 16), jurisdiction: :federal)).to be(true)
      expect(described_class.holiday?(Date.new(2026, 4, 16), jurisdiction: :guam)).to be(false)
      expect(described_class.holiday_on(Date.new(2026, 10, 12), jurisdiction: :federal).name).to eq("Columbus Day")
    end
  end

  describe "2027 holiday schedules" do
    it "lists every 2027 federal holiday including Saturday, Sunday, and Dec 31 year-boundary observances" do
      expected = [
        [ :new_years_day, Date.new(2027, 1, 1), Date.new(2027, 1, 1), false ],
        [ :mlk_day, Date.new(2027, 1, 18), Date.new(2027, 1, 18), false ],
        [ :washingtons_birthday, Date.new(2027, 2, 15), Date.new(2027, 2, 15), false ],
        [ :memorial_day, Date.new(2027, 5, 31), Date.new(2027, 5, 31), false ],
        [ :juneteenth, Date.new(2027, 6, 18), Date.new(2027, 6, 19), true ],
        [ :independence_day, Date.new(2027, 7, 5), Date.new(2027, 7, 4), true ],
        [ :labor_day, Date.new(2027, 9, 6), Date.new(2027, 9, 6), false ],
        [ :columbus_day, Date.new(2027, 10, 11), Date.new(2027, 10, 11), false ],
        [ :veterans_day, Date.new(2027, 11, 11), Date.new(2027, 11, 11), false ],
        [ :thanksgiving_day, Date.new(2027, 11, 25), Date.new(2027, 11, 25), false ],
        [ :christmas_day, Date.new(2027, 12, 24), Date.new(2027, 12, 25), true ],
        [ :new_years_day, Date.new(2027, 12, 31), Date.new(2028, 1, 1), true ]
      ]

      holidays = described_class.holidays_for(2027, jurisdiction: :federal)

      expect(holidays.map { |h| [ h.key, h.date, h.actual_date, h.observed? ] }).to eq(expected)
      holidays.each do |entry|
        expect(entry.source).to include("5 U.S.C. § 6103")
        expect(described_class.holiday?(entry.date, jurisdiction: :federal)).to be(true)
        expect(described_class.business_day?(entry.date, jurisdiction: :federal)).to be(false)
      end
    end

    it "lists every 2027 Guam legal holiday including Sunday, Saturday, and Dec 31 observances" do
      expected = [
        [ :new_years_day, Date.new(2027, 1, 1), Date.new(2027, 1, 1), false ],
        [ :mlk_day, Date.new(2027, 1, 18), Date.new(2027, 1, 18), false ],
        [ :guam_history_and_chamoru_heritage_day, Date.new(2027, 3, 1), Date.new(2027, 3, 1), false ],
        [ :memorial_day, Date.new(2027, 5, 31), Date.new(2027, 5, 31), false ],
        [ :independence_day, Date.new(2027, 7, 5), Date.new(2027, 7, 4), true ],
        [ :liberation_day, Date.new(2027, 7, 21), Date.new(2027, 7, 21), false ],
        [ :labor_day, Date.new(2027, 9, 6), Date.new(2027, 9, 6), false ],
        [ :all_souls_day, Date.new(2027, 11, 2), Date.new(2027, 11, 2), false ],
        [ :veterans_day, Date.new(2027, 11, 11), Date.new(2027, 11, 11), false ],
        [ :thanksgiving_day, Date.new(2027, 11, 25), Date.new(2027, 11, 25), false ],
        [ :our_lady_of_camarin_day, Date.new(2027, 12, 8), Date.new(2027, 12, 8), false ],
        [ :christmas_day, Date.new(2027, 12, 24), Date.new(2027, 12, 25), true ],
        [ :new_years_day, Date.new(2027, 12, 31), Date.new(2028, 1, 1), true ]
      ]

      holidays = described_class.holidays_for(2027, jurisdiction: :guam)

      expect(holidays.map { |h| [ h.key, h.date, h.actual_date, h.observed? ] }).to eq(expected)
      holidays.each do |entry|
        expect(entry.source).to include("1 GCA § 1000")
        expect(described_class.holiday?(entry.date, jurisdiction: :guam)).to be(true)
        expect(described_class.business_day?(entry.date, jurisdiction: :guam)).to be(false)
      end
    end

    it "lists every 2027 IRS deposit legal holiday (dates, DC names, and statutory citations) against D.C. Code § 28-2701" do
      expected = [
        [ :new_years_day, "New Year's Day", Date.new(2027, 1, 1), Date.new(2027, 1, 1), false ],
        [ :mlk_day, "Dr. Martin Luther King, Jr.'s Birthday", Date.new(2027, 1, 18), Date.new(2027, 1, 18), false ],
        [ :washingtons_birthday, "Washington's Birthday", Date.new(2027, 2, 15), Date.new(2027, 2, 15), false ],
        [ :dc_emancipation_day, "District of Columbia Emancipation Day", Date.new(2027, 4, 16), Date.new(2027, 4, 16), false ],
        [ :memorial_day, "Memorial Day", Date.new(2027, 5, 31), Date.new(2027, 5, 31), false ],
        [ :juneteenth, "Juneteenth National Independence Day", Date.new(2027, 6, 18), Date.new(2027, 6, 19), true ],
        [ :independence_day, "Independence Day", Date.new(2027, 7, 5), Date.new(2027, 7, 4), true ],
        [ :labor_day, "Labor Day", Date.new(2027, 9, 6), Date.new(2027, 9, 6), false ],
        [ :indigenous_peoples_day, "Indigenous Peoples' Day", Date.new(2027, 10, 11), Date.new(2027, 10, 11), false ],
        [ :veterans_day, "Veterans Day", Date.new(2027, 11, 11), Date.new(2027, 11, 11), false ],
        [ :thanksgiving_day, "Thanksgiving Day", Date.new(2027, 11, 25), Date.new(2027, 11, 25), false ],
        [ :christmas_day, "Christmas Day", Date.new(2027, 12, 24), Date.new(2027, 12, 25), true ],
        [ :new_years_day, "New Year's Day", Date.new(2027, 12, 31), Date.new(2028, 1, 1), true ]
      ]

      holidays = described_class.holidays_for(2027, jurisdiction: :irs_deposit)

      expect(holidays.map { |h| [ h.key, h.name, h.date, h.actual_date, h.observed? ] }).to eq(expected)
      holidays.each do |entry|
        expect(entry.source).to include(
          "D.C. Code § 28-2701",
          "IRC § 7503",
          "26 CFR § 301.7503-1(b)",
          "26 CFR § 31.6302-1(c)"
        )
        expect(entry.source).not_to include("5 U.S.C.", "E.O. 11582")
        expect(described_class.holiday?(entry.date, jurisdiction: :irs_deposit)).to be(true)
        expect(described_class.business_day?(entry.date, jurisdiction: :irs_deposit)).to be(false)
        expect(described_class.holiday_on(entry.date, jurisdiction: :irs_deposit)).to eq(entry)
      end
    end
  end

  describe "jurisdiction differences" do
    it "does not treat federal-only holidays as Guam holidays" do
      federal_only_dates = [
        Date.new(2026, 2, 16), # Washington's Birthday
        Date.new(2026, 6, 19), # Juneteenth
        Date.new(2026, 10, 12), # Columbus Day
        Date.new(2027, 2, 15), # Washington's Birthday
        Date.new(2027, 6, 18), # Juneteenth (observed)
        Date.new(2027, 10, 11) # Columbus Day
      ]

      federal_only_dates.each do |date|
        expect(described_class.holiday?(date, jurisdiction: :federal)).to be(true)
        expect(described_class.holiday?(date, jurisdiction: :irs_deposit)).to be(true)
        expect(described_class.holiday?(date, jurisdiction: :guam)).to be(false)
        expect(described_class.business_day?(date, jurisdiction: :guam)).to be(true)
      end
    end

    it "does not treat Guam-only holidays as federal or IRS deposit holidays" do
      guam_only_dates = [
        Date.new(2026, 3, 2), # Guam History and CHamoru Heritage Day
        Date.new(2026, 7, 21), # Liberation Day
        Date.new(2026, 11, 2), # All Souls' Day
        Date.new(2026, 12, 8), # Our Lady of Camarin Day
        Date.new(2027, 3, 1), # Guam History and CHamoru Heritage Day
        Date.new(2027, 7, 21), # Liberation Day
        Date.new(2027, 11, 2), # All Souls' Day
        Date.new(2027, 12, 8) # Our Lady of Camarin Day
      ]

      guam_only_dates.each do |date|
        expect(described_class.holiday?(date, jurisdiction: :guam)).to be(true)
        expect(described_class.business_day?(date, jurisdiction: :guam)).to be(false)
        expect(described_class.holiday?(date, jurisdiction: :federal)).to be(false)
        expect(described_class.business_day?(date, jurisdiction: :federal)).to be(true)
        expect(described_class.holiday?(date, jurisdiction: :irs_deposit)).to be(false)
        expect(described_class.business_day?(date, jurisdiction: :irs_deposit)).to be(true)
      end
    end
  end

  describe "weekend observance shifts" do
    it "shifts Saturday Independence Day 2026 to Friday July 3 and keeps Saturday non-business" do
      described_class.jurisdictions.each do |jurisdiction|
        expect(described_class.holiday?(Date.new(2026, 7, 3), jurisdiction: jurisdiction)).to be(true)
        expect(described_class.business_day?(Date.new(2026, 7, 3), jurisdiction: jurisdiction)).to be(false)
        expect(described_class.holiday?(Date.new(2026, 7, 4), jurisdiction: jurisdiction)).to be(false)
        expect(described_class.business_day?(Date.new(2026, 7, 4), jurisdiction: jurisdiction)).to be(false)
      end
    end

    it "shifts Sunday Independence Day 2027 to Monday July 5 and keeps Sunday non-business" do
      described_class.jurisdictions.each do |jurisdiction|
        expect(described_class.holiday?(Date.new(2027, 7, 4), jurisdiction: jurisdiction)).to be(false)
        expect(described_class.business_day?(Date.new(2027, 7, 4), jurisdiction: jurisdiction)).to be(false)
        expect(described_class.holiday?(Date.new(2027, 7, 5), jurisdiction: jurisdiction)).to be(true)
        expect(described_class.business_day?(Date.new(2027, 7, 5), jurisdiction: jurisdiction)).to be(false)
      end
    end

    it "shifts Saturday Juneteenth 2027 to Friday June 18 for federal and IRS deposit only" do
      [ :federal, :irs_deposit ].each do |jurisdiction|
        expect(described_class.holiday?(Date.new(2027, 6, 18), jurisdiction: jurisdiction)).to be(true)
        expect(described_class.business_day?(Date.new(2027, 6, 18), jurisdiction: jurisdiction)).to be(false)
        expect(described_class.holiday?(Date.new(2027, 6, 19), jurisdiction: jurisdiction)).to be(false)
      end
      expect(described_class.business_day?(Date.new(2027, 6, 18), jurisdiction: :guam)).to be(true)
    end

    it "shifts Saturday Christmas 2027 to Friday December 24 and Saturday New Year's Day 2028 to Friday December 31, 2027" do
      described_class.jurisdictions.each do |jurisdiction|
        expect(described_class.holiday?(Date.new(2027, 12, 24), jurisdiction: jurisdiction)).to be(true)
        expect(described_class.business_day?(Date.new(2027, 12, 24), jurisdiction: jurisdiction)).to be(false)
        expect(described_class.holiday?(Date.new(2027, 12, 25), jurisdiction: jurisdiction)).to be(false)

        nyd_observed = described_class.holiday_on(Date.new(2027, 12, 31), jurisdiction: jurisdiction)
        expect(nyd_observed.key).to eq(:new_years_day)
        expect(nyd_observed.actual_date).to eq(Date.new(2028, 1, 1))
        expect(nyd_observed.observed?).to be(true)
        expect(described_class.business_day?(Date.new(2027, 12, 31), jurisdiction: jurisdiction)).to be(false)
      end
    end
  end

  describe ".add_business_days" do
    it "skips weekends and observed holidays moving forward" do
      # Thu Jul 2, 2026 + 1 business day skips Fri Jul 3 (observed) + Sat/Sun -> Mon Jul 6
      expect(described_class.add_business_days(Date.new(2026, 7, 2), 1, jurisdiction: :federal))
        .to eq(Date.new(2026, 7, 6))
      # Starting on observed holiday Fri Jul 3 + 1 business day -> Mon Jul 6
      expect(described_class.add_business_days(Date.new(2026, 7, 3), 1, jurisdiction: :guam))
        .to eq(Date.new(2026, 7, 6))
      # Fri Jul 2, 2027 + 1 business day skips Sat/Sun + Mon Jul 5 (observed) -> Tue Jul 6
      expect(described_class.add_business_days(Date.new(2027, 7, 2), 1, jurisdiction: :federal))
        .to eq(Date.new(2027, 7, 6))
    end

    it "handles jurisdiction-specific holidays differently when stepping across them" do
      # Apr 15, 2026 (Wed) + 1 business day: skips Thu Apr 16 (DC Emancipation) for :irs_deposit only
      expect(described_class.add_business_days(Date.new(2026, 4, 15), 1, jurisdiction: :irs_deposit))
        .to eq(Date.new(2026, 4, 17))
      expect(described_class.add_business_days(Date.new(2026, 4, 15), 1, jurisdiction: :federal))
        .to eq(Date.new(2026, 4, 16))
      expect(described_class.add_business_days(Date.new(2026, 4, 15), 1, jurisdiction: :guam))
        .to eq(Date.new(2026, 4, 16))

      # Jul 20, 2026 (Mon) + 1 business day: skips Tue Jul 21 (Liberation Day) for :guam only
      expect(described_class.add_business_days(Date.new(2026, 7, 20), 1, jurisdiction: :guam))
        .to eq(Date.new(2026, 7, 22))
      expect(described_class.add_business_days(Date.new(2026, 7, 20), 1, jurisdiction: :irs_deposit))
        .to eq(Date.new(2026, 7, 21))

      # Dec 7, 2026 (Mon) + 3 business days: Guam skips Tue Dec 8 (Our Lady of Camarin Day)
      expect(described_class.add_business_days(Date.new(2026, 12, 7), 3, jurisdiction: :guam))
        .to eq(Date.new(2026, 12, 11))
      expect(described_class.add_business_days(Date.new(2026, 12, 7), 3, jurisdiction: :federal))
        .to eq(Date.new(2026, 12, 10))
    end

    it "supports negative business day offsets across holidays and weekends" do
      # Mon Jul 6, 2026 - 1 business day skips Sun, Sat, Fri Jul 3 (observed) -> Thu Jul 2
      expect(described_class.add_business_days(Date.new(2026, 7, 6), -1, jurisdiction: :federal))
        .to eq(Date.new(2026, 7, 2))
      # Mon Apr 19, 2027 - 1 business day skips Sun, Sat, Fri Apr 16 (DC Emancipation) -> Thu Apr 15 for :irs_deposit
      expect(described_class.add_business_days(Date.new(2027, 4, 19), -1, jurisdiction: :irs_deposit))
        .to eq(Date.new(2027, 4, 15))
      expect(described_class.add_business_days(Date.new(2027, 4, 19), -1, jurisdiction: :federal))
        .to eq(Date.new(2027, 4, 16))
    end

    it "crosses the 2026 -> 2027 year boundary accurately in both directions" do
      # Thu Dec 31, 2026 + 1 business day skips Fri Jan 1, 2027 (New Year's Day) + Sat/Sun -> Mon Jan 4, 2027
      described_class.jurisdictions.each do |jurisdiction|
        expect(described_class.add_business_days(Date.new(2026, 12, 31), 1, jurisdiction: jurisdiction))
          .to eq(Date.new(2027, 1, 4))
        expect(described_class.add_business_days(Date.new(2027, 1, 4), -1, jurisdiction: jurisdiction))
          .to eq(Date.new(2026, 12, 31))
      end

      # Thu Dec 24, 2026 + 5 business days: skips Fri Dec 25 + weekend, counts Dec 28-31 (4), skips Jan 1 + weekend, lands Mon Jan 4 (5)
      expect(described_class.add_business_days(Date.new(2026, 12, 24), 5, jurisdiction: :irs_deposit))
        .to eq(Date.new(2027, 1, 4))
    end

    it "handles late December 2027 up to Dec 30 and raises when crossing into unsupported 2028" do
      # Thu Dec 23, 2027 + 4 business days skips Fri Dec 24 (Christmas observed) + weekend -> Mon 27, Tue 28, Wed 29, Thu 30
      expect(described_class.add_business_days(Date.new(2027, 12, 23), 4, jurisdiction: :federal))
        .to eq(Date.new(2027, 12, 30))

      # Adding one more business day skips Fri Dec 31 (NYD 2028 observed) and enters unsupported 2028
      described_class.jurisdictions.each do |jurisdiction|
        expect { described_class.add_business_days(Date.new(2027, 12, 30), 1, jurisdiction: jurisdiction) }
          .to raise_error(BusinessCalendar::UnsupportedYearError, /2028/)
      end
    end

    it "raises UnsupportedYearError when stepping backward from early January 2026 into 2025" do
      described_class.jurisdictions.each do |jurisdiction|
        expect { described_class.add_business_days(Date.new(2026, 1, 2), -1, jurisdiction: jurisdiction) }
          .to raise_error(BusinessCalendar::UnsupportedYearError, /2025/)
      end
    end

    it "returns the input date unchanged when n is zero even on weekends or holidays" do
      saturday = Date.new(2026, 4, 4)
      observed_holiday = Date.new(2026, 7, 3)

      described_class.jurisdictions.each do |jurisdiction|
        expect(described_class.add_business_days(saturday, 0, jurisdiction: jurisdiction)).to eq(saturday)
        expect(described_class.add_business_days(observed_holiday, 0, jurisdiction: jurisdiction)).to eq(observed_holiday)
      end
    end

    it "steps accurately when starting from a Saturday or Sunday" do
      saturday = Date.new(2026, 4, 4)
      sunday = Date.new(2026, 4, 5)

      described_class.jurisdictions.each do |jurisdiction|
        expect(described_class.add_business_days(saturday, 1, jurisdiction: jurisdiction)).to eq(Date.new(2026, 4, 6))
        expect(described_class.add_business_days(sunday, 1, jurisdiction: jurisdiction)).to eq(Date.new(2026, 4, 6))
        expect(described_class.add_business_days(saturday, -1, jurisdiction: jurisdiction)).to eq(Date.new(2026, 4, 3))
        expect(described_class.add_business_days(sunday, -1, jurisdiction: jurisdiction)).to eq(Date.new(2026, 4, 3))
      end
    end

    it "supports the IRC 7503 roll-forward pattern for IRS deposit deadlines" do
      roll_forward = lambda do |due_on|
        if described_class.business_day?(due_on, jurisdiction: :irs_deposit)
          due_on
        else
          described_class.add_business_days(due_on, 1, jurisdiction: :irs_deposit)
        end
      end

      expect(roll_forward.call(Date.new(2026, 4, 15))).to eq(Date.new(2026, 4, 15))
      expect(roll_forward.call(Date.new(2026, 4, 16))).to eq(Date.new(2026, 4, 17))
      expect(roll_forward.call(Date.new(2026, 7, 3))).to eq(Date.new(2026, 7, 6))
      expect(roll_forward.call(Date.new(2026, 7, 4))).to eq(Date.new(2026, 7, 6))
      expect(roll_forward.call(Date.new(2027, 4, 16))).to eq(Date.new(2027, 4, 19))
      expect(roll_forward.call(Date.new(2027, 7, 4))).to eq(Date.new(2027, 7, 6))
      expect(roll_forward.call(Date.new(2027, 7, 5))).to eq(Date.new(2027, 7, 6))
    end

    it "supports the 26 CFR 31.6302-1(c)(2)(iii) semiweekly deposit rule when Memorial Day Monday shifts a Wednesday due date to Thursday" do
      # Normal Wed-Fri semiweekly period ending Fri May 15, 2026: +3 business days -> Wed May 20, 2026
      expect(described_class.add_business_days(Date.new(2026, 5, 15), 3, jurisdiction: :irs_deposit))
        .to eq(Date.new(2026, 5, 20))

      # Memorial Day week: Wed-Fri semiweekly period ending Fri May 22, 2026;
      # Mon May 25 (Memorial Day) is skipped, moving the normal Wednesday (May 27) deposit to Thu May 28, 2026
      expect(described_class.add_business_days(Date.new(2026, 5, 22), 3, jurisdiction: :irs_deposit))
        .to eq(Date.new(2026, 5, 28))

      # Same rule in 2027: Fri May 28, 2027 + 3 business days skips Mon May 31 (Memorial Day) -> Thu Jun 3, 2027
      expect(described_class.add_business_days(Date.new(2027, 5, 28), 3, jurisdiction: :irs_deposit))
        .to eq(Date.new(2027, 6, 3))
    end
  end

  describe "non-holiday lookups and immutability" do
    it "returns nil from holiday_on for a regular business day" do
      regular_day = Date.new(2026, 4, 8)

      described_class.jurisdictions.each do |jurisdiction|
        expect(described_class.holiday_on(regular_day, jurisdiction: jurisdiction)).to be_nil
        expect(described_class.holiday?(regular_day, jurisdiction: jurisdiction)).to be(false)
        expect(described_class.business_day?(regular_day, jurisdiction: jurisdiction)).to be(true)
      end
    end

    it "returns frozen Holiday value objects with frozen metadata" do
      described_class.supported_years.each do |year|
        described_class.jurisdictions.each do |jurisdiction|
          described_class.holidays_for(year, jurisdiction: jurisdiction).each do |entry|
            expect(entry).to be_frozen
            expect(entry.name).to be_frozen
            expect(entry.source).to be_frozen
          end
        end
      end
    end
  end

  describe "data integrity invariants" do
    it "has no duplicate observed dates within any year and jurisdiction" do
      described_class.supported_years.each do |year|
        described_class.jurisdictions.each do |jurisdiction|
          dates = described_class.holidays_for(year, jurisdiction: jurisdiction).map(&:date)
          expect(dates.uniq.size).to eq(dates.size)
        end
      end
    end

    it "uniquely identifies entries by [key, actual_date.year] even when a key repeats in the same calendar year" do
      described_class.supported_years.each do |year|
        described_class.jurisdictions.each do |jurisdiction|
          entries = described_class.holidays_for(year, jurisdiction: jurisdiction)
          identities = entries.map { |entry| [ entry.key, entry.actual_date.year ] }

          expect(identities.uniq.size).to eq(entries.size)
        end
      end

      described_class.jurisdictions.each do |jurisdiction|
        nyd_entries = described_class.holidays_for(2027, jurisdiction: jurisdiction)
          .select { |entry| entry.key == :new_years_day }

        expect(nyd_entries.map { |entry| [ entry.date, entry.actual_date.year ] }).to eq([
          [ Date.new(2027, 1, 1), 2027 ],
          [ Date.new(2027, 12, 31), 2028 ]
        ])
      end
    end

    it "observes every statutory holiday on a Monday through Friday" do
      described_class.supported_years.each do |year|
        described_class.jurisdictions.each do |jurisdiction|
          described_class.holidays_for(year, jurisdiction: jurisdiction).each do |entry|
            expect(entry.date.saturday? || entry.date.sunday?).to be(false),
              "Expected #{entry.key} (#{entry.date}) in #{jurisdiction} #{year} to be observed on a weekday"
          end
        end
      end
    end
  end
end
