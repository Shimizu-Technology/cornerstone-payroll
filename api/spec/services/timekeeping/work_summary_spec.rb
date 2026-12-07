# frozen_string_literal: true

require "rails_helper"

RSpec.describe Timekeeping::WorkSummary do
  let(:company) { create(:company) }
  let(:summary) { described_class.new(company: company, worker_name: "Ana Cruz", kind: "employee", employee: nil) }
  let(:today) { Date.new(2026, 12, 8) }

  def keys
    TenantScope.with_company(company.id) { summary.available_periods(today).map { |period| [ period.key, period.source ] } }
  end

  def pay_period!(start_date, end_date, **attributes)
    TenantScope.with_company(company.id) do
      create(:pay_period, company: company, start_date: start_date, end_date: end_date, pay_date: end_date + 5, **attributes)
    end
  end

  def schedule(rule, weekday: nil, anchor: nil)
    instance_double(CompanyPaySchedule, period_rule: rule, period_start_weekday: weekday, period_anchor_date: anchor)
  end

  it "lists each regular run's dates once, newest first, and leaves out runs that aren't regular" do
    voided = TenantScope.with_company(company.id) do
      create(:pay_period, :voided, company: company, start_date: Date.new(2026, 11, 16), end_date: Date.new(2026, 11, 29), pay_date: Date.new(2026, 12, 4))
    end
    pay_period!(voided.start_date, voided.end_date, status: "committed", committed_at: Time.current)
    pay_period!(Date.new(2026, 11, 30), Date.new(2026, 12, 13))
    pay_period!(Date.new(2026, 12, 14), Date.new(2026, 12, 27))
    pay_period!(Date.new(2026, 12, 1), Date.new(2026, 12, 2), parallel_run: true)

    expect(keys).to eq([ [ "2026-11-30..2026-12-13", "pay_run" ], [ "2026-11-16..2026-11-29", "pay_run" ] ])
  end

  it "adds the pay schedule's periods after the last run" do
    pay_period!(Date.new(2026, 11, 2), Date.new(2026, 11, 15))
    allow(CompanyPaySchedule).to receive(:for_date).and_return(schedule("biweekly", weekday: 1, anchor: Date.new(2026, 11, 2)))

    expect(keys).to eq([
      [ "2026-11-30..2026-12-13", "schedule" ], [ "2026-11-16..2026-11-29", "schedule" ], [ "2026-11-02..2026-11-15", "pay_run" ]
    ])
  end

  it "builds weekly and semimonthly schedule periods" do
    allow(CompanyPaySchedule).to receive(:for_date).and_return(schedule("weekly", weekday: 1))
    expect(keys.first).to eq([ "2026-12-07..2026-12-13", "schedule" ])
    expect(keys.size).to eq(described_class::MAX_SCHEDULED_PERIODS)

    allow(CompanyPaySchedule).to receive(:for_date).and_return(schedule("semimonthly"))
    expect(keys.first(3)).to eq([
      [ "2026-12-01..2026-12-15", "schedule" ], [ "2026-11-16..2026-11-30", "schedule" ], [ "2026-11-01..2026-11-15", "schedule" ]
    ])
  end

  it "covers today since the last run when nothing else does, and falls back to months with no runs or schedule" do
    pay_period!(Date.new(2026, 11, 16), Date.new(2026, 11, 29))
    expect(keys.first).to eq([ "2026-11-30..2026-12-08", "open" ])

    TenantScope.with_company(company.id) { PayPeriod.where(company_id: company.id).delete_all }
    expect(keys.first(2)).to eq([ [ "2026-12-01..2026-12-31", "month" ], [ "2026-11-01..2026-11-30", "month" ] ])
    expect(keys.size).to eq(described_class::FALLBACK_MONTHS)
  end

  it "formats hours from exact minutes" do
    expect([ 0, 1, 30, 485, 1440, -20 ].map { |minutes| described_class.hours(minutes) }).to eq(%w[0.00 0.02 0.50 8.08 24.00 -0.33])
  end
end
