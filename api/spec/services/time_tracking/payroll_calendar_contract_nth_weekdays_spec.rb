# frozen_string_literal: true

require "rails_helper"

RSpec.describe "TimeTracking::PayrollCalendarContract and calendar consumers with semimonthly_nth_weekdays" do
  let(:company) { create(:company, pay_frequency: "semimonthly") }
  let(:actor) { create(:user, company: company, role: "admin") }

  def confirm_foundation!(offset:, workweek_day: 4, cutoff_days: 1)
    company.company_pay_schedules.create!(
      frequency: "semimonthly",
      period_rule: "semimonthly_nth_weekdays",
      semimonthly_weekday: 3, # Wednesday
      semimonthly_first_ordinal: 2,
      semimonthly_second_ordinal: 4,
      pay_date_rule: "days_after_period_end",
      pay_date_offset_days: offset,
      time_tracking_cutoff_rule: "before_pay_date",
      time_tracking_cutoff_days: cutoff_days,
      timezone: "Pacific/Guam",
      source: "operator_confirmed",
      confirmation_status: "confirmed",
      confirmed_by: actor,
      confirmed_at: Time.current,
      notes: "Synthetic nth-weekday schedule",
      effective_on: Date.new(2026, 1, 1)
    )
    company.company_workweeks.create!(
      starts_on_weekday: workweek_day,
      starts_at_minutes: 0,
      timezone: "Pacific/Guam",
      source: "operator_confirmed",
      confirmation_status: "confirmed",
      confirmed_by: actor,
      confirmed_at: Time.current,
      notes: "Synthetic confirmed workweek",
      effective_on: Date.new(2026, 1, 1)
    )
  end

  def create_calendar_capable_source!(workweek_name: "thursday")
    source = create(:time_tracking_source, company: company, source_type: "custom",
      authorization_origin: "https://clock.example.com")
    TimeTracking::ConnectionIdentity.verify_and_pin!(
      source: source,
      payload: {
        "source" => "synthetic_clock",
        "integration" => {
          "source_type" => "synthetic_clock",
          "protocol" => TimeTracking::Connector::PROTOCOL,
          "protocol_version" => "1.0",
          "source_instance_id" => SecureRandom.uuid,
          "capabilities" => %w[payroll_calendar_v2],
          "policy_constraints" => {
            "time_zones" => [ "Pacific/Guam" ],
            "workweek_starts" => [ workweek_name ],
            "cutoff_rules" => [ "before_pay_date" ],
            "frequencies" => [ "semimonthly" ]
          }
        }
      }
    )
    source.reload
  end

  it "accepts on-grid semimonthly_nth_weekdays periods when offset >= 1 and rejects off-grid dates" do
    # 2nd & 4th Wed, offset 3 -> period ends on Sundays (e.g. Apr 19, May 10); starts on Mondays
    confirm_foundation!(offset: 3, workweek_day: 1, cutoff_days: 1)

    # 21-day period after 5-Wednesday April: Mon Apr 20..Sun May 10, paid Wed May 13
    on_grid = create(:pay_period, company: company,
      start_date: Date.new(2026, 4, 20), end_date: Date.new(2026, 5, 10), pay_date: Date.new(2026, 5, 13))
    payload = TimeTracking::PayrollCalendarContract.new(on_grid).payload
    expect(payload).to include("start_date" => "2026-04-20", "end_date" => "2026-05-10", "pay_date" => "2026-05-13")

    # Off-grid start date -> rejected with period_dates_invalid
    off_grid = create(:pay_period, company: company,
      start_date: Date.new(2026, 4, 21), end_date: Date.new(2026, 5, 10), pay_date: Date.new(2026, 5, 13))
    expect { TimeTracking::PayrollCalendarContract.new(off_grid).validate! }
      .to raise_error(AirePayrollCalendar::Contract::Error) { |error|
        expect(error.code).to eq("period_dates_invalid")
      }
  end

  it "refuses lag-0 schedules with exact contract error across Contract, Presenter, and Publisher" do
    confirm_foundation!(offset: 0, workweek_day: 4, cutoff_days: 1)
    source = create_calendar_capable_source!(workweek_name: "thursday")
    period = create(:pay_period, company: company,
      start_date: Date.new(2026, 4, 23), end_date: Date.new(2026, 5, 13), pay_date: Date.new(2026, 5, 13))

    expect { TimeTracking::PayrollCalendarContract.new(period).validate! }
      .to raise_error(AirePayrollCalendar::Contract::Error, "The scheduled payday must follow the work period") { |error|
        expect(error.code).to eq("pay_date_invalid")
      }

    presented = AirePayrollCalendar::Presenter.call(period, now: Time.utc(2026, 5, 1, 0, 0, 0))
    expect(presented).to include(
      eligible: false,
      eligibility_code: "pay_date_invalid",
      eligibility_error: "The scheduled payday must follow the work period",
      can_publish: false
    )

    expect {
      AirePayrollCalendar::Publisher.new(pay_period: period, source: source, actor: actor,
        now: Time.utc(2026, 5, 1, 0, 0, 0)).call
    }.to raise_error(AirePayrollCalendar::Contract::Error, "The scheduled payday must follow the work period") { |error|
      expect(error.code).to eq("pay_date_invalid")
    }
  end

  it "keeps AirePayrollCalendar::Contract rejecting semimonthly_nth_weekdays unchanged" do
    confirm_foundation!(offset: 3, workweek_day: 0, cutoff_days: 1)
    aire_source = create(:time_tracking_source, company: company, source_type: "aire_services")
    period = create(:pay_period, company: company,
      start_date: Date.new(2026, 4, 20), end_date: Date.new(2026, 5, 10), pay_date: Date.new(2026, 5, 13))

    expect { AirePayrollCalendar::Contract.new(period, source: aire_source).validate! }
      .to raise_error(AirePayrollCalendar::Contract::Error)
  end

  it "keeps 24 periods/year in GuamTaxCalculatorV2 and SalaryPayrollCalculator for semimonthly" do
    expect(GuamTaxCalculatorV2::PAY_FREQUENCIES.fetch("semimonthly")).to eq(24)
    expect(SalaryPayrollCalculator::PERIODS_PER_YEAR.fetch("semimonthly")).to eq(24)
  end
end
