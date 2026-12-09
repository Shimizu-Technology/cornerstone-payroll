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

  describe "void and redo" do
    let(:voided) do
      TenantScope.with_company(company.id) do
        create(:pay_period, :voided, company: company, start_date: Date.new(2026, 11, 16), end_date: Date.new(2026, 11, 29),
          pay_date: Date.new(2026, 12, 4))
      end
    end

    def runs
      keys.select { |_, source| source == "pay_run" }
    end

    def redo!(source, **attributes)
      TenantScope.with_company(company.id) do
        create(:pay_period, :correction_run, company: company, source_pay_period: source, run_purpose: "correction",
          run_purpose_source: "system_correction", start_date: source.start_date, end_date: source.end_date,
          pay_date: source.pay_date, **attributes)
      end
    end

    it "lists a voided regular run's redo once, in the voided run's place" do
      redo!(voided)

      expect(runs).to eq([ [ "2026-11-16..2026-11-29", "pay_run" ] ])
    end

    it "keeps the redo of a redo, and a redo that moved the dates" do
      first = redo!(voided)
      first.update_columns(status: "committed", correction_status: "voided")
      redo!(first, start_date: Date.new(2026, 11, 17), end_date: Date.new(2026, 11, 30))

      expect(runs).to eq([ [ "2026-11-17..2026-11-30", "pay_run" ] ])
    end

    it "leaves out the redo of a run that wasn't a regular pay period" do
      bonus = pay_period!(Date.new(2026, 11, 16), Date.new(2026, 11, 29), run_purpose: "bonus", status: "committed", committed_at: Time.current)
      bonus.update_columns(correction_status: "voided")
      redo!(bonus)

      expect(runs).to eq([])
    end

    it "leaves out retired history" do
      batch = TenantScope.with_company(company.id) { create(:historical_import_batch, company: company) }
      retired = pay_period!(Date.new(2026, 11, 2), Date.new(2026, 11, 15))
      retired.update_columns(status: "retired_history", retired_to_historical_import_batch_id: batch.id)
      pay_period!(Date.new(2026, 11, 16), Date.new(2026, 11, 29))

      expect(runs).to eq([ [ "2026-11-16..2026-11-29", "pay_run" ] ])
    end
  end

  it "never reads pay runs for a time-only contributor, who gets the schedule or calendar months" do
    allow(CompanyPaySchedule).to receive(:for_date).and_return(nil)
    pay_period!(Date.new(2026, 11, 16), Date.new(2026, 11, 29))
    contributor = described_class.new(company: company, worker_name: "Owner", kind: "time_only")
    expect(PayPeriod).not_to receive(:where)

    periods = TenantScope.with_company(company.id) { contributor.available_periods(today) }
    expect(periods.map { |period| [ period.key, period.source ] }.first(2)).to eq([
      [ "2026-12-01..2026-12-31", "month" ], [ "2026-11-01..2026-11-30", "month" ]
    ])

    allow(CompanyPaySchedule).to receive(:for_date).and_return(schedule("biweekly", weekday: 1, anchor: Date.new(2026, 11, 2)))
    periods = TenantScope.with_company(company.id) { contributor.available_periods(today) }
    expect(periods.map(&:source).uniq).to eq([ "schedule" ])
  end

  it "formats hours from exact minutes" do
    expect([ 0, 1, 30, 485, 1440, -20 ].map { |minutes| described_class.hours(minutes) }).to eq(%w[0.00 0.02 0.50 8.08 24.00 -0.33])
  end
end
