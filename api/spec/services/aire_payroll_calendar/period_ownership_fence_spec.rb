# frozen_string_literal: true

require "rails_helper"

# p3.16 (#889): once a company has a dated ownership fence, nothing external
# can claim a period native Payroll timekeeping owns: not a calendar publication
# for a precreated draft, not a cutoff change, not a delayed delivery, not a
# delayed finalizer event. Periods before the boundary keep working.
RSpec.describe "AIRE payroll calendar and finalizer intake under the period ownership fence" do
  include ActiveSupport::Testing::TimeHelpers
  include PeriodOwnershipFenceHelpers

  let(:guam) { Time.find_zone!("Pacific/Guam") }
  let(:now) { guam.local(2026, 10, 10, 9) }
  let(:effective_on) { Date.new(2026, 10, 16) }
  let(:company) { create(:company, pay_frequency: "semimonthly") }
  let(:actor) { create(:user, company: company) }
  let(:source) { create(:time_tracking_source, company: company, source_type: "aire_services", cutoff_enforcement_starts_on: Date.new(2026, 10, 1), shared_secret: "integration-secret") }
  let!(:schedule) do
    persist_legacy_configuration(CompanyPaySchedule,
      company: company, frequency: "semimonthly", period_rule: "semimonthly", pay_date_rule: "semimonthly_15th_and_month_end",
      time_tracking_cutoff_rule: "after_previous_regular_payday", time_tracking_cutoff_days: 7, payroll_cutoff_at_minutes: 1020,
      timezone: "Pacific/Guam", source: "operator_confirmed", confirmation_status: "confirmed", confirmed_by: actor,
      confirmed_at: Time.current, effective_on: Date.new(2026, 1, 1), notes: "Confirmed semimonthly calendar")
  end
  let!(:workweek) do
    CompanyWorkweek.create!(company: company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam",
      source: "operator_confirmed", confirmation_status: "confirmed", confirmed_by: actor, confirmed_at: Time.current,
      effective_on: Date.new(2026, 1, 1), notes: "Confirmed Sunday workweek")
  end
  let!(:previous_regular) do
    create(:pay_period, company: company, company_pay_schedule: schedule, company_workweek: workweek,
      start_date: Date.new(2026, 9, 16), end_date: Date.new(2026, 9, 30), pay_date: Date.new(2026, 10, 15))
  end
  let!(:legacy_period) do
    create(:pay_period, company: company, company_pay_schedule: schedule, company_workweek: workweek,
      start_date: Date.new(2026, 10, 1), end_date: Date.new(2026, 10, 15), pay_date: Date.new(2026, 10, 31))
  end
  # Precreated before the handoff, as a draft.
  let!(:native_period) do
    create(:pay_period, company: company, company_pay_schedule: schedule, company_workweek: workweek,
      start_date: Date.new(2026, 10, 16), end_date: Date.new(2026, 10, 31), pay_date: Date.new(2026, 11, 15))
  end
  let(:straddling_period) do
    create(:pay_period, company: company, company_pay_schedule: schedule, company_workweek: workweek,
      start_date: Date.new(2026, 11, 1), end_date: Date.new(2026, 11, 15), pay_date: Date.new(2026, 11, 30))
  end
  let(:fence_state) { "native_active" }

  around { |example| travel_to(now) { example.run } }

  before do
    allow(AirePayrollCalendarPublication).to receive(:dispatch_one!)
    source
  end

  def fence!(state: fence_state, on: effective_on)
    force_fence!(company, actor, state: state, generation: state == "legacy_only" ? 0 : 1, effective_on: on)
  end

  def publish(period)
    AirePayrollCalendar::Publisher.new(pay_period: period, source: source, actor: actor, now: now).call
  end

  def owned_by_native_error
    satisfy do |error|
      error.is_a?(Timekeeping::PeriodOwnershipFence::PeriodOwnedByNative) &&
        error.code == "period_owned_by_native_timekeeping" && error.status == :conflict
    end
  end

  describe AirePayrollCalendar::Publisher do
    it "is untouched for a company with no fence" do
      expect(publish(native_period).created).to be(true)
    end

    %w[activating_native native_active rolling_back_to_legacy].each do |state|
      it "refuses to publish a precreated draft for a native-owned period while #{state}" do
        fence!(state: state)
        expect { publish(native_period) }.to raise_error(Timekeeping::PeriodOwnershipFence::PeriodOwnedByNative) do |error|
          expect(error.code).to eq("period_owned_by_native_timekeeping")
          expect(error.details).to include(ownership: "native", state: state, native_effective_on: "2026-10-16", pay_period_id: native_period.id)
        end
        expect(source.aire_payroll_calendar_periods).to be_empty
        expect(AirePayrollCalendarPublication).not_to have_received(:dispatch_one!)
      end
    end

    it "keeps publishing the last legacy period before the boundary" do
      fence!
      result = publish(legacy_period)
      expect(result.created).to be(true)
      expect(result.publication.payload).to include("start_date" => "2026-10-01", "end_date" => "2026-10-15")
    end

    it "refuses a period that spans the boundary, failing closed" do
      fence!(on: Date.new(2026, 11, 8))
      expect { publish(straddling_period) }.to raise_error(Timekeeping::PeriodOwnershipFence::PeriodOwnedByNative) do |error|
        expect(error.details).to include(ownership: "boundary_overlap")
      end
    end

    it "is open to every period again once a rollback completes (legacy_only)" do
      fence!(state: "legacy_only")
      expect(publish(native_period).created).to be(true)
    end

    it "does not let a precreated, already-published draft be republished or rescheduled after the switch" do
      expect(publish(native_period).created).to be(true)
      fence!
      expect { publish(native_period) }.to raise_error(Timekeeping::PeriodOwnershipFence::PeriodOwnedByNative)
    end
  end

  describe AirePayrollCalendar::CutoffChange do
    let(:owner) { create(:user, company: company, role: :org_admin, organization: company.organization) }

    def change(period, action: "lock_now")
      described_class.new(pay_period: period, action: action, reason: "Holiday week", actor: owner, now: now)
    end

    it "refuses an external cutoff change for a native-owned period, whatever else is true of it" do
      fence!
      expect { change(native_period).call }.to raise_error(owned_by_native_error)
      expect(AirePayrollCutoffOverride.where(pay_period_id: native_period.id)).to be_empty
    end

    it "still reaches the normal checks for a legacy period" do
      fence!
      expect { change(legacy_period).call }.to raise_error(AirePayrollCalendar::CutoffChange::Error, /Publish this pay period to time tracking/)
    end
  end

  describe AirePayrollCalendar::Delivery do
    let(:client) { instance_double(TimeTracking::Client) }
    let(:legacy_calendar) { create(:aire_payroll_calendar_period, company: company, time_tracking_source: source, pay_period: legacy_period) }
    let(:native_calendar) { create(:aire_payroll_calendar_period, company: company, time_tracking_source: source, pay_period: native_period) }

    def queued_publication(calendar)
      period = calendar.pay_period
      record = build(:aire_payroll_calendar_publication, aire_payroll_calendar_period: calendar, next_delivery_attempt_at: now)
      record.payload = record.payload.merge("start_date" => period.start_date.iso8601, "end_date" => period.end_date.iso8601,
        "overtime_policy" => AirePayrollCalendar::Contract::OVERTIME_POLICY)
      record.payload_checksum = TimeTracking::CanonicalPayload.checksum(record.payload)
      record.save!
      record
    end

    def deliver(publication)
      described_class.new(publication_id: publication.id, now: now, client_factory: ->(*) { client }).call
    end

    before { allow(client).to receive(:publish_payroll_calendar_period) }

    it "stops a delayed delivery for a period native timekeeping now owns, for good" do
      publication = queued_publication(native_calendar)
      fence!

      expect(deliver(publication)).to include(status: "fenced")
      expect(client).not_to have_received(:publish_payroll_calendar_period)
      expect(publication.reload).to have_attributes(delivery_status: "failed", next_delivery_attempt_at: nil, delivery_attempts: 0)
      expect(publication.last_error).to start_with("period_owned_by_native_timekeeping")
      expect(deliver(publication)).to include(status: "fenced")
    end

    it "still delivers a delayed legacy-period delivery" do
      publication = queued_publication(legacy_calendar)
      fence!
      allow(client).to receive(:publish_payroll_calendar_period).and_return(
        "payroll_calendar_period" => publication.payload.slice("start_date", "end_date", "pay_date", "cutoff_at", "overtime_policy").merge(
          "external_pay_period_id" => legacy_calendar.external_pay_period_id, "schedule_version" => publication.schedule_version,
          "publication_id" => publication.publication_id, "status" => "scheduled", "cutoff_state" => "upcoming"
        )
      )

      expect(deliver(publication)[:status]).to eq("delivered")
      expect(client).to have_received(:publish_payroll_calendar_period).once
    end
  end

  describe AirePayrollEvents::Receiver do
    let(:legacy_calendar) { create(:aire_payroll_calendar_period, company: company, time_tracking_source: source, pay_period: legacy_period) }
    let(:native_calendar) { create(:aire_payroll_calendar_period, company: company, time_tracking_source: source, pay_period: native_period) }
    let(:batch_payload) { build_aire_batch_payload }

    before { allow(AirePayrollEvent).to receive(:dispatch_one!) }

    def receive_for(calendar)
      publication = create(:aire_payroll_calendar_publication, aire_payroll_calendar_period: calendar, delivery_status: "delivered")
      payload = build_aire_finalized_event(calendar_period: calendar, publication: publication, batch_payload: batch_payload)
      described_class.new(payload: payload, shared_secret: "integration-secret", idempotency_key: payload.fetch("event_id")).call
    end

    it "refuses a delayed finalizer for a native-owned period" do
      fence!
      expect { receive_for(native_calendar) }.to raise_error(owned_by_native_error)
      expect(AirePayrollEvent.count).to eq(0)
      expect(AirePayrollEvent).not_to have_received(:dispatch_one!)
    end

    it "still accepts a delayed finalizer for a legacy period" do
      fence!
      expect(receive_for(legacy_calendar).created).to be(true)
    end

    it "accepts both with no fence" do
      expect(receive_for(native_calendar).created).to be(true)
    end

    it "takes the fence inside the transaction that persists the event, so a handoff waits for the write" do
      baseline = AirePayrollEvent.connection.open_transactions
      depths = []
      allow(Timekeeping::PeriodOwnershipFence).to receive(:require_external_writable!).and_wrap_original do |original, **kwargs|
        depths << AirePayrollEvent.connection.open_transactions
        original.call(**kwargs)
      end
      fence!(state: "legacy_only")

      expect(receive_for(legacy_calendar).created).to be(true)
      expect(depths).to eq([ baseline + 1 ])
    end

    it "still replays a repeated delivery of the same event from inside the transaction" do
      fence!(state: "legacy_only")
      publication = create(:aire_payroll_calendar_publication, aire_payroll_calendar_period: legacy_calendar, delivery_status: "delivered")
      payload = build_aire_finalized_event(calendar_period: legacy_calendar, publication: publication, batch_payload: batch_payload)
      receive = -> { described_class.new(payload: payload, shared_secret: "integration-secret", idempotency_key: payload.fetch("event_id")).call }

      expect(receive.call.created).to be(true)
      expect(receive.call.created).to be(false)
      expect(AirePayrollEvent.count).to eq(1)
    end
  end

  describe AirePayrollEvents::Verifier do
    let(:batch_payload) { build_aire_batch_payload }
    let(:client) { instance_double(TimeTracking::Client, payroll_batch: batch_payload) }

    def event_for(calendar, batch_payload: self.batch_payload)
      publication = create(:aire_payroll_calendar_publication, aire_payroll_calendar_period: calendar, delivery_status: "delivered")
      payload = build_aire_finalized_event(calendar_period: calendar, publication: publication, batch_payload: batch_payload)
      AirePayrollEvent.create!(
        aire_payroll_calendar_period: calendar, aire_payroll_calendar_publication: publication, time_tracking_source: source,
        event_id: payload.fetch("event_id"), event_type: payload.fetch("event_type"), occurred_at: Time.iso8601(payload.fetch("occurred_at")),
        payload: payload, payload_checksum: TimeTracking::CanonicalPayload.checksum(payload),
        payroll_batch_id: payload.dig("payroll_batch", "id"), payroll_batch_checksum: payload.dig("payroll_batch", "checksum"),
        next_verification_attempt_at: now
      )
    end

    def verify(event, factory: ->(*) { client })
      described_class.new(event_id: event.id, now: now, client_factory: factory).call
    end

    let(:legacy_calendar) { create(:aire_payroll_calendar_period, company: company, time_tracking_source: source, pay_period: legacy_period) }
    let(:native_calendar) { create(:aire_payroll_calendar_period, company: company, time_tracking_source: source, pay_period: native_period) }

    it "stops an event for a native-owned period for good before it asks the source for anything" do
      event = event_for(native_calendar)
      fence!

      expect(verify(event)).to include(status: "fenced")
      expect(client).not_to have_received(:payroll_batch)
      expect(event.reload).to have_attributes(verification_status: "rejected", next_verification_attempt_at: nil, verification_attempts: 0)
      expect(event.last_error).to start_with("period_owned_by_native_timekeeping")
      expect(verify(event)).to include(status: "rejected")
    end

    it "stops an event whose period was fenced while its batch was being fetched, without marking it verified" do
      # The handoff starts on October 1, so the period the event finalizes is
      # native-owned from the moment the fence appears.
      event = event_for(legacy_calendar)
      factory = lambda do |*|
        fence!(on: Date.new(2026, 10, 1))
        client
      end

      expect(verify(event, factory: factory)).to include(status: "fenced")
      expect(event.reload).to have_attributes(verification_status: "rejected", verified_at: nil, verified_batch_summary: {})
      expect(source.reload.last_synced_at).to be_nil
    end

    it "still verifies an event for a legacy period" do
      event = event_for(legacy_calendar)
      fence!

      expect(verify(event)).to include(status: "verified")
      expect(event.reload).to be_verified
    end
  end
end
