# frozen_string_literal: true

require "rails_helper"

# p2.09 (#977): Operations Board periods and ChST due dates.
RSpec.describe PracticeOperationSchedule do
  def period(date, recurrence, interval: nil, anchor: nil)
    found = described_class.period_for(Date.iso8601(date), recurrence: recurrence, interval: interval,
      anchor: anchor && Date.iso8601(anchor))
    found && [ found.start_on.iso8601, found.end_on.iso8601 ]
  end

  it "puts a date in its weekly, monthly, quarterly and annual period" do
    expect(period("2026-12-09", "weekly")).to eq(%w[2026-12-07 2026-12-13])
    expect(period("2026-12-09", "monthly")).to eq(%w[2026-12-01 2026-12-31])
    expect(period("2026-11-09", "quarterly")).to eq(%w[2026-10-01 2026-12-31])
    expect(period("2026-02-28", "annually")).to eq(%w[2026-01-01 2026-12-31])
    expect(described_class.period_for(Date.new(2026, 1, 1), recurrence: "monthly").key).to eq("2026-01-01..2026-01-31")
  end

  it "counts biweekly and custom periods from the anchor, or a fixed Monday, so a date always lands in one period" do
    expect(period("2026-12-09", "biweekly", anchor: "2026-12-01")).to eq(%w[2026-12-01 2026-12-14])
    expect(period("2026-12-15", "biweekly", anchor: "2026-12-01")).to eq(%w[2026-12-15 2026-12-28])
    expect(period("2026-11-30", "biweekly", anchor: "2026-12-01")).to eq(%w[2026-11-17 2026-11-30])
    expect(period("2026-12-09", "biweekly")).to eq(period("2026-12-10", "biweekly"))
    expect(period("2026-12-09", "custom", interval: 10, anchor: "2026-12-01")).to eq(%w[2026-12-01 2026-12-10])
    expect(period("2026-12-09", "custom")).to be_nil
    expect(period("2026-12-09", "hourly")).to be_nil
  end

  it "adds Guam business days, skipping weekends and Guam holidays where the calendar has them" do
    # Thursday Dec 31, 2026; Friday Jan 1, 2027 is New Year's Day.
    expect(described_class.add_business_days(Date.new(2026, 12, 31), 1)).to eq(Date.new(2027, 1, 4))
    expect(described_class.add_business_days(Date.new(2027, 1, 4), -1)).to eq(Date.new(2026, 12, 31))
    expect(described_class.add_business_days(Date.new(2026, 12, 8), 0)).to eq(Date.new(2026, 12, 8))
    # Outside the calendar's years only weekends are skipped.
    expect(described_class.add_business_days(Date.new(2030, 1, 4), 1)).to eq(Date.new(2030, 1, 7))
  end

  it "places due dates from either end of the period and orders tasks after their dependencies" do
    task = PracticeOperationTemplateTask.new(due_offset_value: -3, due_offset_unit: "days", due_offset_from: "period_end")
    month = described_class.period_for(Date.new(2026, 12, 9), recurrence: "monthly")
    expect(described_class.due_on(task, month)).to eq(Date.new(2026, 12, 28))
    expect(described_class.due_on(PracticeOperationTemplateTask.new, month)).to be_nil

    expect(described_class.dependency_order({ 3 => [ 1, 2 ], 1 => [], 2 => [ 1 ] })).to eq([ 1, 2, 3 ])
    expect { described_class.dependency_order({ 1 => [ 2 ], 2 => [ 1 ] }) }.to raise_error(ArgumentError, /cycle/)
    expect(described_class.reaches?({ 1 => [ 2 ], 2 => [ 3 ] }, [ 1 ], 3)).to be(true)
    expect(described_class.reaches?({ 1 => [ 2 ] }, [ 1 ], 3)).to be(false)
  end
end
