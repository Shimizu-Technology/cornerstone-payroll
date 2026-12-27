# frozen_string_literal: true

require "rails_helper"

# Phase 2, piece 1: the team hours views offer "This pay period" and "Last
# pay period", dates only, for staff, client managers and supervisors alike.
RSpec.describe Timekeeping::WorkSummary, ".quick_pay_periods" do
  let(:company) { create(:company) }
  let(:today) { Date.new(2026, 12, 30) }

  def run!(start_date, end_date, **attributes)
    create(:pay_period, company: company, start_date: start_date, end_date: end_date, pay_date: end_date + 5, **attributes)
  end

  it "names this and last pay period from the company's pay runs, with start and end dates only" do
    TenantScope.with_company(company.id) do
      run!(Date.new(2026, 12, 13), Date.new(2026, 12, 26), status: "committed", committed_at: Time.current)
      run!(Date.new(2026, 12, 27), Date.new(2027, 1, 9), status: "draft")

      expect(described_class.quick_pay_periods(company, today: today)).to eq(
        "current" => { "start_date" => "2026-12-27", "end_date" => "2027-01-09" },
        "last" => { "start_date" => "2026-12-13", "end_date" => "2026-12-26" }
      )
    end
  end

  it "uses the active semi-monthly pay schedule when no pay run exists yet" do
    TenantScope.with_company(company.id) do
      create(:company_pay_schedule, company: company)

      expect(described_class.quick_pay_periods(company, today: today)).to eq(
        "current" => { "start_date" => "2026-12-16", "end_date" => "2026-12-31" },
        "last" => { "start_date" => "2026-12-01", "end_date" => "2026-12-15" }
      )
    end
  end

  it "ignores voided, comparison, bonus and off-cycle runs" do
    TenantScope.with_company(company.id) do
      create(:company_pay_schedule, company: company)
      run!(Date.new(2026, 12, 20), Date.new(2027, 1, 2), status: "committed", committed_at: 2.days.ago,
        correction_status: "voided", voided_at: 1.day.ago)
      run!(Date.new(2026, 12, 21), Date.new(2027, 1, 3), status: "approved", parallel_run: true)
      run!(Date.new(2026, 12, 22), Date.new(2027, 1, 4), status: "approved", run_purpose: "bonus")
      run!(Date.new(2026, 12, 23), Date.new(2027, 1, 5), status: "committed", committed_at: Time.current,
        run_purpose: "off_cycle_tips", includes_base_salary: false)

      expect(described_class.quick_pay_periods(company, today: today)).to eq(
        "current" => { "start_date" => "2026-12-16", "end_date" => "2026-12-31" },
        "last" => { "start_date" => "2026-12-01", "end_date" => "2026-12-15" }
      )
    end
  end

  it "keeps Last pay period from the pay schedule when the first pay run is this one" do
    TenantScope.with_company(company.id) do
      create(:company_pay_schedule, company: company)
      run!(Date.new(2026, 12, 16), Date.new(2026, 12, 31), status: "draft")

      expect(described_class.quick_pay_periods(company, today: today)).to eq(
        "current" => { "start_date" => "2026-12-16", "end_date" => "2026-12-31" },
        "last" => { "start_date" => "2026-12-01", "end_date" => "2026-12-15" }
      )
    end
  end

  it "leaves out a run marked voided by its void date alone" do
    TenantScope.with_company(company.id) do
      create(:company_pay_schedule, company: company)
      run!(Date.new(2026, 12, 21), Date.new(2027, 1, 3), status: "approved", voided_at: Time.current)

      expect(described_class.quick_pay_periods(company, today: today)["current"]).to eq(
        "start_date" => "2026-12-16", "end_date" => "2026-12-31"
      )
    end
  end

  it "follows a twice-a-month weekday schedule" do
    TenantScope.with_company(company.id) do
      schedule = create(:company_pay_schedule, company: company, period_rule: "semimonthly_nth_weekdays", pay_date_offset_days: 5,
        semimonthly_weekday: 3, semimonthly_first_ordinal: 2, semimonthly_second_ordinal: 4)
      current = PaySchedule::NthWeekdayCalendar.period_containing(schedule, today)
      last = PaySchedule::NthWeekdayCalendar.period_containing(schedule, current.first - 1)
      expect(current.first).to be <= today

      expect(described_class.quick_pay_periods(company, today: today)).to eq(
        "current" => { "start_date" => current.first.iso8601, "end_date" => current.last.iso8601 },
        "last" => { "start_date" => last.first.iso8601, "end_date" => last.last.iso8601 }
      )
    end
  end

  it "offers no pay period when the company has neither pay runs nor a pay schedule" do
    TenantScope.with_company(company.id) do
      expect(described_class.quick_pay_periods(company, today: today)).to eq({})
    end
  end
end
