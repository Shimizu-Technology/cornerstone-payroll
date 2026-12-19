# frozen_string_literal: true

require "rails_helper"

RSpec.describe Form941x::StatutoryCalendar do
  def observed(year, key)
    described_class.holidays(year).find { |holiday| holiday.key == key }&.date
  end

  describe ".next_business_day for April 15 deadlines (26 USC 7503)" do
    {
      2026 => Date.new(2026, 4, 15), # Wednesday
      2027 => Date.new(2027, 4, 15), # Thursday
      2028 => Date.new(2028, 4, 18), # Sat; Apr 16 Sun, Emancipation Day observed Mon Apr 17
      2029 => Date.new(2029, 4, 17), # Sun; Mon Apr 16 is Emancipation Day
      2030 => Date.new(2030, 4, 15), # Monday, no shift
      2031 => Date.new(2031, 4, 15), # Tuesday
      2032 => Date.new(2032, 4, 15), # Thursday
      2033 => Date.new(2033, 4, 18), # Friday, but Emancipation Day (Sat Apr 16) is observed Fri Apr 15
      2034 => Date.new(2034, 4, 18), # Sat; Emancipation Day observed Mon Apr 17
      2035 => Date.new(2035, 4, 17), # Sun; Mon Apr 16 is Emancipation Day
      2040 => Date.new(2040, 4, 17)  # Sun; Mon Apr 16 is Emancipation Day
    }.each do |year, expected|
      it "moves April 15, #{year} to #{expected.strftime('%A, %B %-d, %Y')}" do
        expect(described_class.next_business_day(Date.new(year, 4, 15))).to eq(expected)
      end
    end

    it "matches past IRS filing deadlines moved by Emancipation Day" do
      expect(described_class.next_business_day(Date.new(2017, 4, 15))).to eq(Date.new(2017, 4, 18))
      expect(described_class.next_business_day(Date.new(2022, 4, 15))).to eq(Date.new(2022, 4, 18))
    end
  end

  describe ".holidays" do
    it "observes D.C. Emancipation Day on the Friday before a Saturday and the Monday after a Sunday" do
      expect(observed(2028, :dc_emancipation_day)).to eq(Date.new(2028, 4, 17))
      expect(observed(2033, :dc_emancipation_day)).to eq(Date.new(2033, 4, 15))
      expect(observed(2029, :dc_emancipation_day)).to eq(Date.new(2029, 4, 16))
      expect(observed(2004, :dc_emancipation_day)).to be_nil
    end

    it "lists every federal legal holiday with weekend observance" do
      # New Year's Day 2028 falls on a Saturday and is observed Friday, December 31, 2027.
      expect(described_class.holidays(2027).map { |holiday| [ holiday.key, holiday.date ] }).to eq([
        [ :new_years_day, Date.new(2027, 1, 1) ],
        [ :mlk_day, Date.new(2027, 1, 18) ],
        [ :washingtons_birthday, Date.new(2027, 2, 15) ],
        [ :dc_emancipation_day, Date.new(2027, 4, 16) ],
        [ :memorial_day, Date.new(2027, 5, 31) ],
        [ :juneteenth, Date.new(2027, 6, 18) ],
        [ :independence_day, Date.new(2027, 7, 5) ],
        [ :labor_day, Date.new(2027, 9, 6) ],
        [ :columbus_day, Date.new(2027, 10, 11) ],
        [ :veterans_day, Date.new(2027, 11, 11) ],
        [ :thanksgiving_day, Date.new(2027, 11, 25) ],
        [ :christmas_day, Date.new(2027, 12, 24) ],
        [ :new_years_day, Date.new(2027, 12, 31) ]
      ])
      expect(described_class.holiday?(Date.new(2027, 12, 31))).to be(true)
    end

    it "adds Juneteenth from 2021 and Inauguration Day every fourth year" do
      expect(observed(2020, :juneteenth)).to be_nil
      expect(observed(2021, :juneteenth)).to eq(Date.new(2021, 6, 18))
      expect(observed(2013, :inauguration_day)).to eq(Date.new(2013, 1, 21))
      expect(observed(2033, :inauguration_day)).to eq(Date.new(2033, 1, 20))
      expect(observed(2030, :inauguration_day)).to be_nil
    end
  end

  describe ".next_business_day" do
    it "skips a holiday and the weekend after it" do
      expect(described_class.next_business_day(Date.new(2027, 12, 24))).to eq(Date.new(2027, 12, 27))
      expect(described_class.next_business_day(Date.new(2027, 2, 28))).to eq(Date.new(2027, 3, 1))
      expect(described_class.next_business_day(Date.new(2026, 11, 26))).to eq(Date.new(2026, 11, 27))
    end

    it "works for years the payroll business calendar does not cover" do
      expect(BusinessCalendar::SUPPORTED_YEARS).not_to include(2035, 2040)
      expect(described_class.next_business_day(Date.new(2035, 4, 15))).to eq(Date.new(2035, 4, 17))
      expect(described_class.next_business_day(Date.new(1990, 4, 15))).to eq(Date.new(1990, 4, 16))
    end

    it "refuses years before Martin Luther King, Jr. Day became a holiday" do
      expect { described_class.next_business_day(Date.new(1985, 4, 15)) }
        .to raise_error(described_class::UnsupportedYearError)
    end
  end
end
