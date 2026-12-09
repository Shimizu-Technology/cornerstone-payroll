# frozen_string_literal: true

require "rails_helper"

RSpec.describe "PayrollIntake::WorkweekEvidence with semimonthly_nth_weekdays" do
  let(:company) { create(:company, pay_frequency: "semimonthly") }
  let(:actor) { create(:user, company: company, role: "admin") }

  before do
    company.company_workweeks.create!(
      starts_on_weekday: 4, # Thursday
      starts_at_minutes: 0,
      timezone: "Pacific/Guam",
      source: "operator_confirmed",
      confirmation_status: "confirmed",
      confirmed_by: actor,
      confirmed_at: Time.current,
      notes: "Confirmed Thursday workweek",
      effective_on: Date.new(2025, 1, 1)
    )
  end

  def create_nth_schedule!(first: 2, second: 4)
    company.company_pay_schedules.create!(
      frequency: "semimonthly",
      period_rule: "semimonthly_nth_weekdays",
      semimonthly_weekday: 3,
      semimonthly_first_ordinal: first,
      semimonthly_second_ordinal: second,
      pay_date_rule: "days_after_period_end",
      pay_date_offset_days: 0,
      timezone: "Pacific/Guam",
      source: "operator_confirmed",
      confirmation_status: "confirmed",
      confirmed_by: actor,
      confirmed_at: Time.current,
      notes: "Synthetic nth-weekday schedule",
      effective_on: Date.new(2025, 1, 1)
    )
  end

  it "accepts 14-day and 21-day periods with source_reports overtime on a (2, 4) schedule" do
    create_nth_schedule!(first: 2, second: 4)

    period_14 = create(:pay_period, company: company,
      start_date: Date.new(2026, 1, 15), end_date: Date.new(2026, 1, 28), pay_date: Date.new(2026, 1, 28))
    period_21 = create(:pay_period, company: company,
      start_date: Date.new(2026, 4, 23), end_date: Date.new(2026, 5, 13), pay_date: Date.new(2026, 5, 13))

    expect { PayrollIntake::WorkweekEvidence.new(pay_period: period_14, overtime_mode: "source_reports").capture! }
      .not_to raise_error
    snapshot = PayrollIntake::WorkweekEvidence.new(pay_period: period_21, overtime_mode: "source_reports").capture!
    expect(snapshot["pay_period_start"]).to eq("2026-04-23")
    expect(snapshot["pay_period_end"]).to eq("2026-05-13")
  end

  it "rejects computed overtime modes and non-matching period lengths on semimonthly_nth_weekdays" do
    create_nth_schedule!(first: 2, second: 4)

    period_21 = create(:pay_period, company: company,
      start_date: Date.new(2026, 4, 23), end_date: Date.new(2026, 5, 13), pay_date: Date.new(2026, 5, 13))
    expect { PayrollIntake::WorkweekEvidence.new(pay_period: period_21, overtime_mode: "weekly_split").capture! }
      .to raise_error(ArgumentError, /Use source-reported overtime for semimonthly/)

    bad_span = create(:pay_period, company: company,
      start_date: Date.new(2026, 4, 23), end_date: Date.new(2026, 5, 7), pay_date: Date.new(2026, 5, 7))
    expect { PayrollIntake::WorkweekEvidence.new(pay_period: bad_span, overtime_mode: "source_reports").capture! }
      .to raise_error(ArgumentError, /valid twice-a-month weekday pay period \(14, 21 days\)/)
  end

  it "still rejects >16-day classic 1st-15th semimonthly periods unchanged" do
    company.company_pay_schedules.create!(
      frequency: "semimonthly",
      period_rule: "semimonthly",
      pay_date_rule: "days_after_period_end",
      pay_date_offset_days: 0,
      timezone: "Pacific/Guam",
      source: "operator_confirmed",
      confirmation_status: "confirmed",
      confirmed_by: actor,
      confirmed_at: Time.current,
      notes: "Classic semimonthly schedule",
      effective_on: Date.new(2025, 1, 1)
    )

    period_21 = create(:pay_period, company: company,
      start_date: Date.new(2026, 4, 23), end_date: Date.new(2026, 5, 13), pay_date: Date.new(2026, 5, 13))
    expect { PayrollIntake::WorkweekEvidence.new(pay_period: period_21, overtime_mode: "source_reports").capture! }
      .to raise_error(ArgumentError, /valid semimonthly pay period \(13–16 days\)/)
  end
end
