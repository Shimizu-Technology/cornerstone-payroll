# frozen_string_literal: true

require "rails_helper"

RSpec.describe PayPeriodReadiness::Check do
  include_context "pay period readiness fixture"

  after { travel_back }

  def alerts_at(time)
    travel_to(time)
    described_class.new(company.reload).alerts
  end

  it "warns that the next period needs a pay run once its cutoff is inside the lead window" do
    alert = alerts_at(guam.local(2026, 12, 3, 9)).sole

    expect(alert).to include(
      company_id: company.id, company_name: "Coral Reef Cleaning", source_kind: "calendar_source", source_name: "AIRE time tracking",
      state: "needs_pay_run", start_date: "2026-11-16", end_date: "2026-11-30", pay_date: "2026-12-15",
      pay_period_id: nil, lead_days: 5, publish_blocker: nil
    )
    expect(Time.iso8601(alert[:cutoff_at])).to eq(cutoff)
    expect(Time.iso8601(alert[:warn_from])).to eq(cutoff - 5.days)
  end

  it "stays quiet before the lead window opens" do
    second_half_run

    expect(alerts_at(guam.local(2026, 12, 2, 16, 59))).to be_empty
    expect(alerts_at(guam.local(2026, 12, 2, 17))).to contain_exactly(include(state: "needs_publication"))
  end

  it "warns that an existing run is not published yet" do
    run = second_half_run

    alert = alerts_at(guam.local(2026, 12, 3, 9)).sole

    expect(alert).to include(state: "needs_publication", pay_period_id: run.id, publish_blocker: nil)
    expect(Time.iso8601(alert[:cutoff_at])).to eq(cutoff)
  end

  it "explains why a run cannot be published yet" do
    second_half_run
    workweek.update_columns(confirmation_status: "needs_confirmation")

    expect(alerts_at(guam.local(2026, 12, 3, 9)).sole).to include(
      state: "needs_publication", publish_blocker: "Confirm the legal overtime workweek before publishing this period"
    )
  end

  it "has no warning once the run is published" do
    publish!(second_half_run)

    expect(alerts_at(guam.local(2026, 12, 3, 9))).to be_empty
    expect(alerts_at(guam.local(2026, 12, 8, 9))).to be_empty
  end

  it "reports a missed cutoff, with or without a run, until payday" do
    expect(alerts_at(guam.local(2026, 12, 7, 17)).sole).to include(state: "cutoff_missed", pay_period_id: nil)

    run = second_half_run
    expect(alerts_at(guam.local(2026, 12, 8, 9)).sole).to include(state: "cutoff_missed", pay_period_id: run.id)
    expect(alerts_at(guam.local(2026, 12, 15, 9)).sole).to include(state: "cutoff_missed")
    expect(alerts_at(guam.local(2026, 12, 16, 9))).to be_empty
  end

  it "clears a missed cutoff once the recovery is imported or the run is committed" do
    run = second_half_run
    create(:time_tracking_import, :finalized_aire_batch, pay_period: run, time_tracking_source: source)
    expect(alerts_at(guam.local(2026, 12, 8, 9))).to be_empty

    TimeTrackingImport.delete_all
    run.update_columns(status: "committed", committed_at: Time.current)
    expect(alerts_at(guam.local(2026, 12, 8, 9))).to be_empty
  end

  it "uses an admin lock time from the run's contract" do
    run = second_half_run
    travel_to(guam.local(2026, 11, 20, 9))
    contract = source.connector.calendar_contract(run)
    allow(contract).to receive(:payload).and_return(contract.payload.merge("cutoff_at" => guam.local(2026, 12, 10, 12).iso8601))
    allow_any_instance_of(TimeTracking::Connector).to receive(:calendar_contract).and_wrap_original do |original, pay_period|
      pay_period.id == run.id ? contract : original.call(pay_period)
    end

    expect(alerts_at(guam.local(2026, 12, 4, 13))).to be_empty
    expect(Time.iso8601(alerts_at(guam.local(2026, 12, 5, 13)).sole[:cutoff_at])).to eq(guam.local(2026, 12, 10, 12))
  end

  context "when the AIRE lock rollout starts after the period" do
    let!(:source) do
      create(:time_tracking_source, company: company, source_type: "aire_services", cutoff_enforcement_starts_on: Date.new(2026, 12, 1))
    end

    it "skips periods that lock manually" do
      expect(alerts_at(guam.local(2026, 12, 8, 9))).to be_empty
    end
  end

  context "with native timekeeping and no external source" do
    before do
      source.update_columns(active: false)
      allow(ModuleSwitch).to receive(:on?).and_call_original
      allow(ModuleSwitch).to receive(:on?).with(have_attributes(id: company.id), Timekeeping::PhoneClock::SWITCH_KEY).and_return(true)
    end

    it "warns until the pay period exists, using the schedule's cutoff" do
      alert = alerts_at(guam.local(2026, 12, 3, 9)).sole
      expect(alert).to include(source_kind: "native_timekeeping", source_name: "Timekeeping", state: "needs_pay_run", pay_period_id: nil)
      expect(Time.iso8601(alert[:cutoff_at])).to eq(cutoff)

      second_half_run
      expect(alerts_at(guam.local(2026, 12, 3, 9))).to be_empty
    end

    it "reports a missed cutoff only while the pay period is still missing" do
      expect(alerts_at(guam.local(2026, 12, 8, 9)).sole).to include(source_kind: "native_timekeeping", state: "cutoff_missed")

      second_half_run
      expect(alerts_at(guam.local(2026, 12, 8, 9))).to be_empty
    end

    it "prefers an external time source when one is active" do
      source.update_columns(active: true)
      expect(alerts_at(guam.local(2026, 12, 3, 9)).sole).to include(source_kind: "calendar_source")
    end
  end

  it "ignores companies with neither a calendar source nor native timekeeping" do
    source.update_columns(active: false)
    expect(alerts_at(guam.local(2026, 12, 3, 9))).to be_empty

    source.update_columns(active: true, source_type: "custom", remote_source_identifier: nil)
    expect(alerts_at(guam.local(2026, 12, 3, 9))).to be_empty

    unconnected = create(:company, organization: org)
    expect(described_class.new(unconnected).alerts).to be_empty
  end

  it "waits for a confirmed schedule and approved history" do
    schedule.update_columns(confirmation_status: "needs_confirmation")
    expect(alerts_at(guam.local(2026, 12, 3, 9))).to be_empty

    schedule.update_columns(confirmation_status: "confirmed")
    allow_any_instance_of(TimeTrackingSource).to receive(:historical_reconciliation_complete?).and_return(false)
    expect(alerts_at(guam.local(2026, 12, 3, 9))).to be_empty
  end

  it "orders missed cutoffs first across companies" do
    travel_to(guam.local(2026, 12, 8, 9))
    other = create(:company, organization: org, name: "Atoll Bakery")
    allow(described_class).to receive(:candidates) { |companies| companies }
    allow_any_instance_of(described_class).to receive(:alerts).and_wrap_original do |original|
      watch = original.receiver
      if watch.instance_variable_get(:@company) == other
        [ { state: "needs_pay_run", cutoff_at: guam.local(2026, 12, 9, 17).iso8601, company_name: "Atoll Bakery" } ]
      else
        original.call
      end
    end

    expect(described_class.for_companies([ other, company ]).map { |alert| alert[:state] }).to eq(%w[cutoff_missed needs_pay_run])
  end
end
