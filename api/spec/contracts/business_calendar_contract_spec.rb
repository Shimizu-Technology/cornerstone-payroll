# frozen_string_literal: true

require "spec_helper"
require_relative "../../app/services/business_calendar"

RSpec.describe "Contract C3: BusinessCalendar" do
  it "exposes the published jurisdictions and supported years" do
    expect(BusinessCalendar.jurisdictions).to eq(%i[federal guam irs_deposit])
    expect(BusinessCalendar.supported_years).to include(2026, 2027)
    expect(BusinessCalendar.jurisdictions).to be_frozen
    expect(BusinessCalendar.supported_years).to be_frozen
  end

  it "defines the published error hierarchy" do
    expect(BusinessCalendar::Error).to be < StandardError
    expect(BusinessCalendar::UnsupportedYearError).to be < BusinessCalendar::Error
    expect(BusinessCalendar::UnknownJurisdictionError).to be < BusinessCalendar::Error
  end

  it "exposes the C3 method signatures" do
    expect(BusinessCalendar.method(:holidays_for).parameters).to eq([ [ :req, :year ], [ :keyreq, :jurisdiction ] ])
    expect(BusinessCalendar.method(:holiday_on).parameters).to eq([ [ :req, :date ], [ :keyreq, :jurisdiction ] ])
    expect(BusinessCalendar.method(:holiday?).parameters).to eq([ [ :req, :date ], [ :keyreq, :jurisdiction ] ])
    expect(BusinessCalendar.method(:business_day?).parameters).to eq([ [ :req, :date ], [ :keyreq, :jurisdiction ] ])
    expect(BusinessCalendar.method(:add_business_days).parameters).to eq([ [ :req, :date ], [ :req, :n ], [ :keyreq, :jurisdiction ] ])
  end

  it "returns sorted, well-formed Holiday entries with sources for every supported year and jurisdiction" do
    BusinessCalendar.supported_years.each do |year|
      BusinessCalendar.jurisdictions.each do |jurisdiction|
        holidays = BusinessCalendar.holidays_for(year, jurisdiction: jurisdiction)

        expect(holidays).to be_an(Array)
        expect(holidays).to be_frozen
        expect(holidays.map(&:date)).to eq(holidays.map(&:date).sort)

        holidays.each do |entry|
          expect(entry).to be_a(BusinessCalendar::Holiday)
          expect(entry.key).to be_a(Symbol)
          expect(entry.name).to be_a(String).and be_present_or_non_empty
          expect(entry.date).to be_a(Date)
          expect(entry.date.year).to eq(year)
          expect(entry.actual_date).to be_a(Date)
          expect(entry.observed?).to eq(entry.date != entry.actual_date)
          expect(entry.source).to be_a(String)
          expect(entry.source.strip).not_to be_empty
        end
      end
    end
  end

  it "treats Saturdays and Sundays as non-business days across all jurisdictions" do
    saturday = Date.new(2026, 4, 4)
    sunday = Date.new(2026, 4, 5)

    BusinessCalendar.jurisdictions.each do |jurisdiction|
      expect(BusinessCalendar.business_day?(saturday, jurisdiction: jurisdiction)).to be(false)
      expect(BusinessCalendar.business_day?(sunday, jurisdiction: jurisdiction)).to be(false)
    end
  end

  it "returns the input date when adding zero business days in a supported year" do
    date = Date.new(2026, 4, 6)

    BusinessCalendar.jurisdictions.each do |jurisdiction|
      expect(BusinessCalendar.add_business_days(date, 0, jurisdiction: jurisdiction)).to eq(date)
    end
  end

  it "advances across a regular weekend with positive and negative business day counts" do
    friday = Date.new(2026, 4, 3)
    monday = Date.new(2026, 4, 6)

    BusinessCalendar.jurisdictions.each do |jurisdiction|
      expect(BusinessCalendar.add_business_days(friday, 1, jurisdiction: jurisdiction)).to eq(monday)
      expect(BusinessCalendar.add_business_days(monday, -1, jurisdiction: jurisdiction)).to eq(friday)
    end
  end

  it "raises UnsupportedYearError for unknown years without silent fallback" do
    [
      [ 2025, Date.new(2025, 1, 6), Date.new(2025, 1, 4) ],
      [ 2028, Date.new(2028, 1, 4), Date.new(2028, 1, 1) ]
    ].each do |unsupported_year, weekday_date, weekend_date|
      expect(weekend_date.saturday? || weekend_date.sunday?).to be(true)

      expect { BusinessCalendar.holidays_for(unsupported_year, jurisdiction: :federal) }
        .to raise_error(BusinessCalendar::UnsupportedYearError, /#{unsupported_year}/)
      expect { BusinessCalendar.holiday_on(weekday_date, jurisdiction: :guam) }
        .to raise_error(BusinessCalendar::UnsupportedYearError, /#{unsupported_year}/)
      expect { BusinessCalendar.holiday?(weekday_date, jurisdiction: :irs_deposit) }
        .to raise_error(BusinessCalendar::UnsupportedYearError, /#{unsupported_year}/)
      expect { BusinessCalendar.business_day?(weekday_date, jurisdiction: :federal) }
        .to raise_error(BusinessCalendar::UnsupportedYearError, /#{unsupported_year}/)
      expect { BusinessCalendar.business_day?(weekend_date, jurisdiction: :federal) }
        .to raise_error(BusinessCalendar::UnsupportedYearError, /#{unsupported_year}/)
      expect { BusinessCalendar.add_business_days(weekday_date, 0, jurisdiction: :federal) }
        .to raise_error(BusinessCalendar::UnsupportedYearError, /#{unsupported_year}/)
    end
  end

  it "raises UnsupportedYearError when add_business_days crosses into an unsupported year" do
    expect { BusinessCalendar.add_business_days(Date.new(2027, 12, 31), 1, jurisdiction: :federal) }
      .to raise_error(BusinessCalendar::UnsupportedYearError, /2028/)
    expect { BusinessCalendar.add_business_days(Date.new(2026, 1, 1), -1, jurisdiction: :guam) }
      .to raise_error(BusinessCalendar::UnsupportedYearError, /2025/)
  end

  it "raises UnknownJurisdictionError for unknown or string jurisdictions" do
    date = Date.new(2026, 4, 6)

    [ :unknown, "federal", "guam", nil ].each do |bad_jurisdiction|
      expect { BusinessCalendar.holidays_for(2026, jurisdiction: bad_jurisdiction) }
        .to raise_error(BusinessCalendar::UnknownJurisdictionError)
      expect { BusinessCalendar.holiday?(date, jurisdiction: bad_jurisdiction) }
        .to raise_error(BusinessCalendar::UnknownJurisdictionError)
      expect { BusinessCalendar.business_day?(date, jurisdiction: bad_jurisdiction) }
        .to raise_error(BusinessCalendar::UnknownJurisdictionError)
      expect { BusinessCalendar.add_business_days(date, 1, jurisdiction: bad_jurisdiction) }
        .to raise_error(BusinessCalendar::UnknownJurisdictionError)
    end
  end

  it "validates types, then jurisdiction, then supported year consistently across all methods" do
    unsupported_date = Date.new(2025, 1, 6)

    expect { BusinessCalendar.holidays_for("2025", jurisdiction: :unknown) }.to raise_error(ArgumentError)
    expect { BusinessCalendar.holiday_on("2025-01-06", jurisdiction: :unknown) }.to raise_error(ArgumentError)
    expect { BusinessCalendar.add_business_days(unsupported_date, 1.5, jurisdiction: :unknown) }.to raise_error(ArgumentError)

    expect { BusinessCalendar.holidays_for(2025, jurisdiction: :unknown) }
      .to raise_error(BusinessCalendar::UnknownJurisdictionError)
    expect { BusinessCalendar.holiday_on(unsupported_date, jurisdiction: :unknown) }
      .to raise_error(BusinessCalendar::UnknownJurisdictionError)
    expect { BusinessCalendar.holiday?(unsupported_date, jurisdiction: :unknown) }
      .to raise_error(BusinessCalendar::UnknownJurisdictionError)
    expect { BusinessCalendar.business_day?(unsupported_date, jurisdiction: :unknown) }
      .to raise_error(BusinessCalendar::UnknownJurisdictionError)
    expect { BusinessCalendar.add_business_days(unsupported_date, 1, jurisdiction: :unknown) }
      .to raise_error(BusinessCalendar::UnknownJurisdictionError)
  end

  it "coerces Holiday observed to a strict boolean" do
    truthy = BusinessCalendar::Holiday.new(
      key: :sample,
      name: "Sample",
      date: Date.new(2026, 7, 3),
      actual_date: Date.new(2026, 7, 4),
      observed: "yes",
      source: "Sample citation"
    )
    falsy = BusinessCalendar::Holiday.new(
      key: :sample,
      name: "Sample",
      date: Date.new(2026, 1, 1),
      actual_date: Date.new(2026, 1, 1),
      observed: nil,
      source: "Sample citation"
    )

    expect(truthy.observed).to be(true)
    expect(truthy.observed?).to be(true)
    expect(falsy.observed).to be(false)
    expect(falsy.observed?).to be(false)
  end

  it "raises ArgumentError for non-Date inputs, DateTime inputs, non-Integer years, or non-Integer step counts" do
    [ "2026-04-06", Time.utc(2026, 4, 6), DateTime.new(2026, 4, 6), nil ].each do |bad_date|
      expect { BusinessCalendar.holiday?(bad_date, jurisdiction: :federal) }.to raise_error(ArgumentError)
      expect { BusinessCalendar.business_day?(bad_date, jurisdiction: :federal) }.to raise_error(ArgumentError)
      expect { BusinessCalendar.add_business_days(bad_date, 1, jurisdiction: :federal) }.to raise_error(ArgumentError)
    end

    expect { BusinessCalendar.holidays_for("2026", jurisdiction: :federal) }.to raise_error(ArgumentError)
    expect { BusinessCalendar.add_business_days(Date.new(2026, 4, 6), 1.5, jurisdiction: :federal) }
      .to raise_error(ArgumentError)
  end

  private

  def be_present_or_non_empty
    satisfy("be a non-empty String") { |value| value.is_a?(String) && !value.strip.empty? }
  end
end
