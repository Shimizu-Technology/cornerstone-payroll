# frozen_string_literal: true

require "rails_helper"

RSpec.describe FulfillmentSteps::DueDateCalculator do
  def due(pay_date, end_date, offset)
    described_class.call(pay_date: pay_date, end_date: end_date, offset: offset)
  end

  it "keeps a payday that is a Guam business day for a zero offset" do
    expect(due(Date.new(2026, 6, 19), Date.new(2026, 6, 14), 0)).to have_attributes(due_on: Date.new(2026, 6, 19), warnings: [])
  end

  it "moves a positive offset that lands on a weekend or Guam holiday to the next business day" do
    expect(due(Date.new(2026, 6, 19), Date.new(2026, 6, 14), 1).due_on).to eq(Date.new(2026, 6, 22))
    # July 21 is Liberation Day.
    expect(due(Date.new(2026, 7, 20), Date.new(2026, 7, 12), 1).due_on).to eq(Date.new(2026, 7, 22))
    expect(due(Date.new(2026, 6, 19), Date.new(2026, 6, 14), 14).due_on).to eq(Date.new(2026, 7, 6))
  end

  it "moves a zero or negative offset to the prior business day, never before the period end date" do
    expect(due(Date.new(2026, 7, 22), Date.new(2026, 7, 12), -1).due_on).to eq(Date.new(2026, 7, 20))
    # Sunday June 21 would move back to Friday June 19, before the June 20 period end.
    expect(due(Date.new(2026, 6, 22), Date.new(2026, 6, 20), -1).due_on).to eq(Date.new(2026, 6, 20))
    expect(due(Date.new(2026, 6, 19), Date.new(2026, 6, 14), -7).due_on).to eq(Date.new(2026, 6, 14))
  end

  it "falls back to weekdays with a warning for any unsupported year without raising" do
    before_2026 = due(Date.new(2025, 6, 20), Date.new(2025, 6, 14), 1)
    expect(before_2026.due_on).to eq(Date.new(2025, 6, 23))
    expect(before_2026.warnings).to eq([ PayrollOperationalDeadlines.unsupported_year_warning(2025) ])

    after_2027 = due(Date.new(2030, 3, 1), Date.new(2030, 2, 22), 14)
    expect(after_2027.due_on).to eq(Date.new(2030, 3, 15))
    expect(after_2027.warnings).to eq([ PayrollOperationalDeadlines.unsupported_year_warning(2030) ])
  end

  it "checks each day's own year when a shift crosses a year boundary" do
    # New Year's Day 2026 is a holiday; the prior day is in unsupported 2025.
    back_into_2025 = due(Date.new(2026, 1, 1), Date.new(2025, 12, 27), 0)
    expect(back_into_2025).to have_attributes(due_on: Date.new(2025, 12, 31),
      warnings: [ PayrollOperationalDeadlines.unsupported_year_warning(2025) ])

    # Sunday Jan 2, 2028 moves forward through unsupported 2028.
    forward_into_2028 = due(Date.new(2027, 12, 31), Date.new(2027, 12, 25), 2)
    expect(forward_into_2028).to have_attributes(due_on: Date.new(2028, 1, 3),
      warnings: [ PayrollOperationalDeadlines.unsupported_year_warning(2028) ])

    # Dec 31, 2027 is the observed New Year's Day holiday in supported 2027.
    back_into_2027 = due(Date.new(2028, 1, 3), Date.new(2027, 12, 25), -3)
    expect(back_into_2027).to have_attributes(due_on: Date.new(2027, 12, 30), warnings: [])

    # Clamping forward to end_date in an unsupported year still records the warning.
    clamped_into_2028 = due(Date.new(2028, 1, 3), Date.new(2028, 1, 1), -3)
    expect(clamped_into_2028).to have_attributes(due_on: Date.new(2028, 1, 1),
      warnings: [ PayrollOperationalDeadlines.unsupported_year_warning(2028) ])
  end

  it "never raises BusinessCalendar::UnsupportedYearError for any offset in range" do
    [ Date.new(2019, 12, 31), Date.new(2025, 12, 29), Date.new(2028, 1, 1), Date.new(2035, 7, 4) ].each do |pay_date|
      CloseoutChecklists::Catalog::DUE_OFFSET_RANGE.each do |offset|
        expect { due(pay_date, pay_date - 6, offset) }.not_to raise_error
      end
    end
  end

  it "returns no date without a pay date or offset" do
    expect(due(nil, Date.new(2026, 6, 14), 0).due_on).to be_nil
    expect(due(Date.new(2026, 6, 19), Date.new(2026, 6, 14), nil).due_on).to be_nil
  end
end
