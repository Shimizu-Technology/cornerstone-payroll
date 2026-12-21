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

    it "locks Organization then Company FOR SHARE before the fence row, in the persistence transaction, so a first activation can't race it" do
      # With no fence row yet, a FOR SHARE on the fence locks nothing. The
      # Company FOR SHARE taken first conflicts with the Company FOR NO KEY
      # UPDATE that Transitions#begin_activation holds while it creates the
      # first row (same Organization -> Company -> fence order), so the event
      # either commits before the fence exists or waits and then sees it.
      baseline = AirePayrollEvent.connection.open_transactions
      locks = []
      callback = lambda do |*, payload|
        sql = payload[:sql].to_s
        next unless sql.match?(/FOR (SHARE|UPDATE|NO KEY UPDATE|KEY SHARE)/)

        table = sql[/FROM "?(organizations|companies|timekeeping_period_ownership_fences)"?/, 1]
        locks << [ table, sql[/FOR (NO KEY UPDATE|KEY SHARE|SHARE|UPDATE)/], AirePayrollEvent.connection.open_transactions ] if table
      end
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { receive_for(native_calendar) }

      ordered = locks.select { |*, depth| depth > baseline }.map(&:first).uniq
      expect(ordered.first(3)).to eq(%w[organizations companies timekeeping_period_ownership_fences])
      expect(locks.find { |table, *| table == "companies" }).to eq([ "companies", "FOR SHARE", baseline + 1 ])
      expect(locks.find { |table, *| table == "timekeeping_period_ownership_fences" }).to eq([ "timekeeping_period_ownership_fences", "FOR SHARE", baseline + 1 ])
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

    it "locks Organization then Company FOR SHARE before the event and fence in both verification transactions" do
      event = event_for(legacy_calendar)
      fence!(state: "legacy_only")
      locks = []
      callback = lambda do |*, payload|
        sql = payload[:sql].to_s
        table = sql[/FROM "?(organizations|companies|aire_payroll_events|timekeeping_period_ownership_fences)"? .*FOR (NO KEY UPDATE|KEY SHARE|SHARE|UPDATE)/m, 1]
        locks << table if table
      end
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { expect(verify(event)).to include(status: "verified") }

      # Each event lock (claim, then mark verified) comes after its own Organization -> Company pair.
      event_locks = locks.each_index.select { |index| locks[index] == "aire_payroll_events" }
      expect(event_locks.size).to eq(2)
      event_locks.each do |index|
        preceding = locks[0...index]
        expect(preceding.last(2)).to eq(%w[organizations companies])
      end
      expect(locks.index("timekeeping_period_ownership_fences")).to be > locks.index("companies")
    end

    it "still verifies an event for a legacy period" do
      event = event_for(legacy_calendar)
      fence!

      expect(verify(event)).to include(status: "verified")
      expect(event.reload).to be_verified
    end
  end

  # The real source-bound AIRE handoff on a real company: no demo, no lifted
  # database trigger. Dark unless PAYROLL_PERIOD_OWNERSHIP_FENCE_ENABLED is
  # "true", the name and meaning aire-services uses for its side.
  describe "a real company under PAYROLL_PERIOD_OWNERSHIP_FENCE_ENABLED" do
    let(:company) { create(:company, pay_frequency: "semimonthly", payroll_environment: "live") }
    let(:owner) { create(:user, company: company, organization: company.organization, role: "org_admin") }
    let(:claims) { { "sub" => "user_owner", "iat" => Time.current.to_i, "fva" => [ 0, 0 ], "two_factor_enabled" => true } }
    let(:native_calendar) { create(:aire_payroll_calendar_period, company: company, time_tracking_source: source, pay_period: native_period) }
    let(:legacy_calendar) { create(:aire_payroll_calendar_period, company: company, time_tracking_source: source, pay_period: legacy_period) }
    let(:batch_payload) { build_aire_batch_payload }
    let(:fence_service) { Timekeeping::PeriodOwnershipFence }

    before { allow(AirePayrollEvent).to receive(:dispatch_one!) }

    def env_gate(value)
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with(fence_service::REAL_COMPANY_ENV_KEY).and_return(value)
    end

    def in_company(&block)
      TenantScope.with_company(company.id, &block)
    end

    def transitions
      fence_transitions(company, owner)
    end

    def begin_activation!
      in_company do
        transitions.begin_activation(request_id: SecureRandom.uuid, native_effective_on: effective_on.iso8601,
          expected_generation: 0, reason: "AIRE hands October 16 on to Payroll")
      end
    end

    def turn_on!(key)
      checks = ModuleSwitch::CHECKS.fetch(key, {}).transform_values { |label| "Confirmed: #{label}" }
      in_company { ModuleSwitch.turn_on!(company, key, actor: owner, expected_id: nil, checks: checks, session_claims: claims) }
    end

    def receive_for(calendar)
      publication = create(:aire_payroll_calendar_publication, aire_payroll_calendar_period: calendar, delivery_status: "delivered")
      payload = build_aire_finalized_event(calendar_period: calendar, publication: publication, batch_payload: batch_payload)
      AirePayrollEvents::Receiver.new(payload: payload, shared_secret: "integration-secret", idempotency_key: payload.fetch("event_id")).call
    end

    [ nil, "", "false", "1", "yes" ].each do |value|
      it "stays dark with the variable #{value.inspect}" do
        env_gate(value)
        expect(fence_service.enabled?(company)).to be(false)
        expect(fence_service.armable?(company)).to be(false)
        expect { begin_activation! }.to raise_error(ModuleSwitch::Off)
        expect(in_company { TimekeepingPeriodOwnershipFence.where(company_id: company.id).count }).to eq(0)
      end
    end

    it "runs the source-bound handoff end to end once it is \"true\": begin, Phone clock on, complete, then AIRE is refused" do
      env_gate(" TRUE ")
      expect(TimeTrackingSource.active.where(company_id: company.id).pluck(:id)).to eq([ source.id ])
      expect(company).not_to be_demo
      # W-F PR 4 keeps an AIRE company's Phone clock off until W-F PR 5 ships
      # (go_live_guard_hold_rule_spec.rb); this handoff runs as if it had.
      allow(Timekeeping::GoLiveGuard).to receive(:converted_history_excluded?).and_return(true)

      # Phone clock stays off while AIRE is the one clock and nothing binds it.
      expect(in_company { ModuleSwitch.phone_clock_single_clock_blocker(company) }).to eq(ModuleSwitch::PHONE_CLOCK_SINGLE_CLOCK_BLOCKER)
      expect(fence_service.armable?(company)).to be(true)

      begun = begin_activation!
      expect(begun.fence).to have_attributes(state: "activating_native", activation_generation: 1, time_tracking_source_id: source.id,
        external_source_key: "aire_services")

      Timekeeping::PolicySettings.record_wording_approval!(company: company, actor: owner, note: "Client approved the wording",
        expected_version: Timekeeping::PolicySettings.for(company).version,
        expected_wording_revision: Timekeeping::PolicySettings::KIOSK_WORDING_REVISION)
      expect(turn_on!(ModuleSwitch::PHONE_CLOCK_KEY)).to be_open
      expect(turn_on!(ModuleSwitch::CUTOFF_CONTROLS_KEY)).to be_open
      expect(fence_service.enabled?(company)).to be(true)
      # Phone clock is on, but no date opens to it until the handoff completes.
      expect(in_company { fence_service.native_block(company: company, work_dates: [ effective_on ]) }).to be_present

      fence = in_company { fence_service.fence_for(company) }
      completed = in_company do
        transitions.complete_activation(request_id: SecureRandom.uuid, expected_generation: fence.activation_generation,
          external_fence_verification: external_fence_verification(fence, source), reason: "AIRE fenced October 16 on")
      end
      expect(completed.fence.state).to eq("native_active")
      expect(in_company { fence_service.native_block(company: company, work_dates: [ effective_on ]) }).to be_nil

      expect { receive_for(native_calendar) }.to raise_error(Timekeeping::PeriodOwnershipFence::PeriodOwnedByNative) { |error|
        expect(error.status).to eq(:conflict)
      }
      expect(receive_for(legacy_calendar).created).to be(true)
    end
  end
end
