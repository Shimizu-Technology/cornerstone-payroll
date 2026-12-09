# frozen_string_literal: true

require "rails_helper"

RSpec.describe BankingCalendar do
  def d(value) = Date.iso8601(value)

  describe "Federal Reserve weekend rule" do
    it "keeps the Friday before a Saturday holiday open, unlike the OPM :federal calendar" do
      %w[2026-07-03 2027-06-18 2027-12-24 2027-12-31].each do |friday|
        expect(described_class.business_day?(d(friday), calendar: "fed_only")).to be(true), friday
      end
      # BusinessCalendar :federal (OPM) closes those Fridays; paydays must not use it.
      expect(BusinessCalendar.business_day?(d("2026-07-03"), jurisdiction: :federal)).to be(false)
      expect(BusinessCalendar.business_day?(d("2027-06-18"), jurisdiction: :federal)).to be(false)
    end

    it "closes the Monday after a Sunday holiday" do
      expect(described_class.closure_on(d("2027-07-05"), calendar: "fed_only")&.name).to eq("Independence Day")
      expect(described_class.closure_on(d("2029-11-12"), calendar: "fed_only")&.observed?).to be(true)
    end
  end

  describe "Guam-only holidays" do
    it "close banks on fed_and_guam and not on fed_only" do
      {
        "2026-03-02" => "Guam History and CHamoru Heritage Day", "2026-07-21" => "Liberation Day",
        "2026-11-02" => "All Souls' Day", "2026-12-08" => "Our Lady of Camarin Day"
      }.each do |date, name|
        expect(described_class.closure_on(d(date), calendar: "fed_and_guam")&.name).to eq(name)
        expect(described_class.business_day?(d(date), calendar: "fed_only")).to be(true)
      end
    end

    it "closes Guam's observed Friday for a Saturday holiday only on fed_and_guam" do
      %w[2026-07-03 2027-12-24 2027-12-31].each do |friday|
        expect(described_class.business_day?(d(friday), calendar: "fed_and_guam")).to be(false), friday
      end
      # Juneteenth isn't a Guam holiday, so Friday June 18, 2027 is open on both.
      expect(described_class.business_day?(d("2027-06-18"), calendar: "fed_and_guam")).to be(true)
    end

    it "closes Federal Reserve-only holidays on both calendars" do
      %w[2026-02-16 2026-06-19 2026-10-12].each do |date|
        expect(described_class.business_day?(d(date), calendar: "fed_and_guam")).to be(false)
        expect(described_class.business_day?(d(date), calendar: "fed_only")).to be(false)
      end
    end
  end

  it "matches the hand-checked Guam tables for 2026 and 2027, plus Good Friday" do
    [ 2026, 2027 ].each do |year|
      expected = BusinessCalendar.holidays_for(year, jurisdiction: :guam).map { |h| [ h.key, h.date, h.actual_date ] }
      actual = described_class.guam_holidays(year).reject { |h| h.key == :good_friday }.map { |h| [ h.key, h.date, h.actual_date ] }
      expect(actual).to eq(expected)
    end
  end

  it "closes Good Friday, computed from Easter, only when Guam holidays count" do
    { 2026 => "2026-04-03", 2027 => "2027-03-26", 2028 => "2028-04-14", 2029 => "2029-03-30", 2030 => "2030-04-19" }.each do |year, date|
      expect(described_class.guam_holidays(year).find { |h| h.key == :good_friday }&.date).to eq(d(date))
      expect(described_class.business_day?(d(date), calendar: "fed_and_guam")).to be(false)
      expect(described_class.business_day?(d(date), calendar: "fed_only")).to be(true)
    end
  end

  it "matches the hand-checked federal tables for 2026 and 2027 except Saturday holidays" do
    [ 2026, 2027 ].each do |year|
      expected = BusinessCalendar.holidays_for(year, jurisdiction: :federal).reject { |h| h.actual_date.saturday? }.map(&:date)
      expect(described_class.federal_reserve_holidays(year).map(&:date)).to eq(expected)
    end
  end

  describe "rule-based years past 2027" do
    {
      2028 => %w[2028-01-17 2028-02-21 2028-05-29 2028-06-19 2028-07-04 2028-09-04 2028-10-09 2028-11-23 2028-12-25],
      2029 => %w[2029-01-01 2029-01-15 2029-02-19 2029-05-28 2029-06-19 2029-07-04 2029-09-03 2029-10-08 2029-11-12 2029-11-22 2029-12-25],
      2030 => %w[2030-01-01 2030-01-21 2030-02-18 2030-05-27 2030-06-19 2030-07-04 2030-09-02 2030-10-14 2030-11-11 2030-11-28 2030-12-25]
    }.each do |year, dates|
      it "computes the #{year} Federal Reserve closures" do
        expect(described_class.federal_reserve_holidays(year).map { |h| h.date.iso8601 }).to eq(dates)
      end
    end

    it "computes the Guam observances for 2028–2030" do
      expect(described_class.guam_holidays(2028).map { |h| h.date.iso8601 }).to eq(
        %w[2028-01-17 2028-03-06 2028-04-14 2028-05-29 2028-07-04 2028-07-21 2028-09-04 2028-11-02 2028-11-10 2028-11-23 2028-12-08 2028-12-25]
      )
      # New Year's Day 2028 (Saturday) is observed on Guam on Friday, December 31, 2027.
      expect(described_class.closure_on(d("2027-12-31"), calendar: "fed_and_guam")).to have_attributes(
        key: :new_years_day, actual_date: d("2028-01-01")
      )
      expect(described_class.guam_holidays(2029).map(&:date)).to include(d("2029-03-05"), d("2029-07-20"), d("2029-11-12"))
      expect(described_class.guam_holidays(2030).map(&:date)).to include(d("2030-03-04"), d("2030-07-22"), d("2030-12-09"))
    end
  end

  it "steps over back-to-back closures" do
    # Fri Jan 1, 2027 holiday, then the weekend.
    expect(described_class.next_business_day(d("2027-01-01"), calendar: "fed_and_guam")).to eq(d("2027-01-04"))
    expect(described_class.previous_business_day(d("2027-01-01"), calendar: "fed_and_guam")).to eq(d("2026-12-31"))
    # Thanksgiving 2027 then the weekend; Friday is open.
    expect(described_class.next_business_day(d("2027-11-25"), calendar: "fed_only")).to eq(d("2027-11-26"))
  end

  it "fails closed outside the supported years" do
    expect { described_class.business_day?(d("2046-01-02"), calendar: "fed_only") }
      .to raise_error(BusinessCalendar::UnsupportedYearError, /2046/)
    expect { described_class.business_day?(d("2024-12-31"), calendar: "fed_only") }
      .to raise_error(BusinessCalendar::UnsupportedYearError)
    expect { described_class.business_day?(d("2027-01-04"), calendar: "guam") }.to raise_error(ArgumentError)
    # Weekends are validated too, not read as closed without a check.
    expect { described_class.business_day?(d("2046-01-06"), calendar: "fed_only") }.to raise_error(BusinessCalendar::UnsupportedYearError)
    expect { described_class.business_day?(d("2027-01-02"), calendar: "guam") }.to raise_error(ArgumentError)
  end
end
