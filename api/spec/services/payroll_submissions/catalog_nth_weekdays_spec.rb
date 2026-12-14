# frozen_string_literal: true

require "rails_helper"

RSpec.describe "PayrollSubmissions::Catalog with semimonthly_nth_weekdays" do
  let(:company) { create(:company, pay_frequency: "semimonthly") }
  let(:actor) { create(:user, company: company, role: "admin") }
  let!(:schedule) do
    company.company_pay_schedules.create!(
      frequency: "semimonthly",
      period_rule: "semimonthly_nth_weekdays",
      semimonthly_weekday: 3,
      semimonthly_first_ordinal: 2,
      semimonthly_second_ordinal: 4,
      pay_date_rule: "days_after_period_end",
      pay_date_offset_days: 0,
      timezone: "Pacific/Guam",
      source: "operator_confirmed",
      confirmation_status: "confirmed",
      confirmed_by: actor,
      confirmed_at: Time.current,
      notes: "Synthetic 2nd & 4th Wednesday",
      effective_on: Date.new(2026, 1, 1)
    )
  end

  it "derives ranges, next_scheduled_entry, and scheduled_cycles across 5-Wednesday months and year boundaries" do
    catalog = PayrollSubmissions::Catalog.new(company: company, today: Date.new(2026, 4, 29))
    expect(catalog.derives_from_schedule?).to be(true)

    # On 5th Wednesday Apr 29, 2026 -> next entry is the 21-day period Apr 23..May 13
    entry = catalog.next_scheduled_entry(on_or_after: Date.new(2026, 4, 29))
    expect(entry).to have_attributes(
      start_date: Date.new(2026, 4, 23),
      end_date: Date.new(2026, 5, 13),
      pay_date: Date.new(2026, 5, 13)
    )

    # Year boundary: Dec 24, 2026..Jan 13, 2027 (21-day period after 5th Wed Dec 30)
    year_end = catalog.next_scheduled_entry(on_or_after: Date.new(2026, 12, 24))
    expect(year_end).to have_attributes(
      start_date: Date.new(2026, 12, 24),
      end_date: Date.new(2027, 1, 13),
      pay_date: Date.new(2027, 1, 13)
    )

    # Full 2026 scheduled_cycles produces all 23 periods starting on/after 2026-01-01 (Jan 14 started 2025-12-25)
    cycles = catalog.scheduled_cycles(schedule, from: Date.new(2026, 1, 1), through: Date.new(2026, 12, 31))
    expect(cycles.first).to have_attributes(start_date: Date.new(2026, 1, 15), end_date: Date.new(2026, 1, 28))
    expect(cycles.last).to have_attributes(start_date: Date.new(2026, 12, 24), end_date: Date.new(2027, 1, 13))
    expect(cycles.size).to eq(24)
    expect(cycles.map { |c| [ c.start_date, c.end_date ] }).to include(
      [ Date.new(2026, 4, 23), Date.new(2026, 5, 13) ],
      [ Date.new(2026, 7, 23), Date.new(2026, 8, 12) ],
      [ Date.new(2026, 9, 24), Date.new(2026, 10, 14) ]
    )
  end
end
