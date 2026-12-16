# frozen_string_literal: true

require "rails_helper"

# p4.02 (#893): live late legacy work goes through LegacyContinuityGuard only
# while the company's period ownership fence is native_active, and only for
# prior periods on the check paths. Everything else runs as before.
RSpec.describe Timekeeping::Cutover::LiveLegacyWork, :check_write_guard do
  include PeriodOwnershipFenceHelpers
  include LiveLegacyLockTrace

  let(:guard_class) { Timekeeping::Cutover::LegacyContinuityGuard }
  let!(:tax_table) { create(:tax_table) }
  let(:company) { create(:company, next_check_number: 5001) }
  let(:actor) { create(:user, company: company, organization: company.organization, role: "admin") }
  let(:prior_period) { create(:pay_period, :committed, company: company, start_date: Date.new(2026, 10, 1), end_date: Date.new(2026, 10, 15), pay_date: Date.new(2026, 10, 20)) }
  let(:native_period) { create(:pay_period, :committed, company: company, start_date: Date.new(2026, 10, 16), end_date: Date.new(2026, 10, 31), pay_date: Date.new(2026, 11, 5)) }
  let(:effective_on) { Date.new(2026, 10, 16) }
  # A fresh query each time: the ledger grows during an example.
  def ledger
    AuditLog.where(company_id: company.id, record_type: guard_class::LEDGER_RECORD_TYPE).order(:id).to_a
  end

  def fence!(state: "native_active", on: effective_on)
    force_fence!(company, actor, state: state, generation: 1, effective_on: on)
  end

  def check_item(period, number)
    create(:payroll_item, :with_check, pay_period: period, employee: create(:employee, company: company), check_number: number, net_pay: 960)
  end

  # A delivery of check as reviewed: its number, amount and fingerprint
  # (CheckIssueReview), which every delivery sends.
  def delivery(check:, on: Date.new(2026, 10, 20))
    { delivered_on: on.iso8601, delivery_method: "hand_delivery", attestation: true,
      expected_check_number: check.check_number, expected_net_pay: check.net_pay.to_s, expected_fingerprint: check.reload.issue_fingerprint }
  end

  def entries(action_type, phase = nil)
    rows = ledger.select { |row| row.metadata["action_type"] == action_type }
    phase ? rows.count { |row| row.metadata["phase"] == phase } : rows.size
  end

  describe "LegacyContinuityGuard.for_active_cutover" do
    it "returns a guard on the fence's date only while the fence is native_active" do
      expect(guard_class.for_active_cutover(company)).to be_nil

      %w[legacy_only activating_native rolling_back_to_legacy].each do |state|
        other = create(:company)
        force_fence!(other, create(:user, company: other, organization: other.organization, role: "admin"), state: state, effective_on: effective_on)
        expect(guard_class.for_active_cutover(other)).to be_nil, state
      end
      fence!
      guard = guard_class.for_active_cutover(company)
      expect(guard).to be_a(guard_class)
      expect(guard.native_effective_on).to eq(effective_on)
      expect(guard_class.for_active_cutover(create(:company))).to be_nil
    end
  end

  describe "the clock fingerprint" do
    it "covers the period ownership fence, so late work that moves it is refused and undone" do
      fence = fence!
      before = guard_class.clock_fingerprint(company)
      TenantScope.with_company(company.id) { fence.update_columns(activated_at: 2.hours.ago) }
      expect(guard_class.clock_fingerprint(company)).not_to eq(before)

      guard = guard_class.for_active_cutover(company)
      item = check_item(prior_period, "6001")
      request = guard.build_request(action_type: "receipt", target_obligation_key: "payroll_item:#{item.id}",
        period_start: prior_period.start_date, period_end: prior_period.end_date, idempotency_key: "fence-move-0001",
        evidence_sha256: "b" * 64)
      expect do
        guard.process!(request) do
          TenantScope.with_company(company.id) { fence.update_columns(rolled_back_at: Time.current) }
          { "status" => "received" }
        end
      end.to raise_error(guard_class::Refusal) { |error| expect(error.code).to eq("legacy_clock_reopen_forbidden") }
      expect(fence.reload.rolled_back_at).to be_nil
      expect(guard.ledger_summary("fence-move-0001")).to eq(started: 1, completed: 0)
    end

    it "moves on any same-state change to the fence, and refuses work that makes one" do
      fence = fence!
      guard = guard_class.for_active_cutover(company)
      item = check_item(prior_period, "6004")
      {
        external_fence_checksum: "c" * 64, fence_nonce: SecureRandom.hex(16), lock_version: fence.lock_version + 1,
        external_fenced_at: 3.hours.ago, native_fenced_at: 3.hours.ago, external_in_flight_accounted_at: 3.hours.ago,
        native_in_flight_accounted_at: 3.hours.ago
      }.each_with_index do |(column, value), index|
        before = guard_class.clock_fingerprint(company)
        TenantScope.with_company(company.id) { fence.reload.update_columns(column => value) }
        expect(guard_class.clock_fingerprint(company)).not_to eq(before), column.to_s
        expect(fence.reload.state).to eq("native_active")

        request = guard.build_request(action_type: "receipt", target_obligation_key: "payroll_item:#{item.id}",
          period_start: prior_period.start_date, period_end: prior_period.end_date, idempotency_key: "same-state-#{index}-0001",
          evidence_sha256: "b" * 64)
        saved = fence.reload.public_send(column)
        changed = column == :lock_version ? saved + 1 : (column.to_s.end_with?("_at") ? 4.hours.ago : SecureRandom.hex(column == :fence_nonce ? 16 : 32))
        expect do
          guard.process!(request) do
            TenantScope.with_company(company.id) { fence.update_columns(column => changed) }
            { "status" => "received" }
          end
        end.to raise_error(guard_class::Refusal) { |error| expect(error.code).to eq("legacy_clock_reopen_forbidden") }
        expect(fence.reload.public_send(column)).to eq(saved), column.to_s
      end
      expect(guard_class::FENCE_FINGERPRINT_COLUMNS).to match_array(%i[
        id state native_effective_on activation_generation fence_nonce external_source_key time_tracking_source_id
        external_fenced_at external_fence_checksum external_in_flight_accounted_at native_fenced_at
        native_in_flight_accounted_at activated_at rolled_back_at lock_version
      ])
    end

    it "watches both fence tables during a rehearsal" do
      expect(guard_class::Isolation::WATCHED_TABLES).to include("timekeeping_period_ownership_fences", "timekeeping_period_ownership_fence_events")
    end
  end

  describe "a late_hours_run obligation" do
    it "is checked against the run's origin pay period and refused across the boundary" do
      fence!
      guard = guard_class.for_active_cutover(company)
      source = create(:time_tracking_source, company: company, source_type: "aire_services")
      adjustment = create(:pay_period, company: company, start_date: prior_period.start_date, end_date: prior_period.end_date,
        pay_date: Date.new(2026, 10, 24), run_purpose: "adjustment", run_purpose_source: "operator_selected")
      run = TimeTrackingLateHoursRun.create!(company: company, time_tracking_source: source, origin_pay_period: prior_period,
        adjustment_pay_period: adjustment, created_by: actor, command_id: SecureRandom.uuid,
        request_payload: { "cases" => [] }, rate_snapshot: [], selection_snapshot: [])
      build = lambda do |start, finish|
        guard.build_request(action_type: "correction", target_obligation_key: "late_hours_run:#{run.id}", period_start: start,
          period_end: finish, idempotency_key: "late-hours-0001", evidence_sha256: "c" * 64)
      end

      expect(guard.evaluate(build.call(prior_period.start_date, prior_period.end_date))).to have_attributes(allowed: true, verdict: :proceed)
      expect(guard.evaluate(build.call(prior_period.start_date, prior_period.end_date - 1)).code).to eq("obligation_period_mismatch")
      expect(guard.evaluate(build.call(effective_on, effective_on + 6)).code).to eq("prior_period_scope_required")
    end
  end

  describe "check delivery (PayrollItem#mark_delivered!)" do
    it "records a prior-period receipt once, replays a repeat and refuses different evidence" do
      fence!
      item = check_item(prior_period, "6001")
      item.mark_printed!(user: actor)

      first = item.mark_delivered!(user: actor, **delivery(check: item))
      repeat = item.mark_delivered!(user: actor, **delivery(check: item))

      expect(first).to include(already_delivered: false)
      expect(repeat).to include(already_delivered: true, event: first[:event])
      expect(item.check_events.deliveries.count).to eq(1)
      expect([ entries("receipt", "started"), entries("receipt", "completed") ]).to eq([ 1, 1 ])
      completed = ledger.find { |row| row.metadata["phase"] == "completed" }
      expect(completed.metadata).to include("target_obligation_key" => "payroll_item:#{item.id}")
      expect(completed.metadata.fetch("outcome")).to include("receipt_id" => first[:event].id, "result_code" => "receipt_recorded")

      expect { item.mark_delivered!(user: actor, **delivery(on: Date.new(2026, 10, 21), check: item)) }
        .to raise_error(ArgumentError, guard_class::MESSAGES.fetch("evidence_conflict"))
      expect(ledger.count).to eq(2)
    end

    it "refuses a stale review on a fenced company instead of replaying the recorded receipt" do
      fence!
      item = check_item(prior_period, "6001")
      item.mark_printed!(user: actor)
      stale = delivery(check: item)
      item.employee.update_columns(address_line1: "88 Moved After Review Rd")
      recorded = item.mark_delivered!(user: actor, **delivery(check: item))
      expect(recorded).to include(already_delivered: false)
      ledger_rows = ledger.count

      [ stale, stale.merge(expected_fingerprint: "0" * 64), stale.merge(expected_net_pay: "959.99"),
        stale.merge(expected_check_number: "6002") ].each do |request|
        expect { item.mark_delivered!(user: actor, **request) }.to raise_error(PayrollItem::ReviewedCheckChanged)
      end
      expect(ledger.count).to eq(ledger_rows)
      expect(item.check_events.deliveries.count).to eq(1)

      # The recorded review still replays, and a different handoff for it is
      # still refused by the guard.
      expect(item.mark_delivered!(user: actor, **delivery(check: item))).to include(already_delivered: true, event: recorded[:event])
      expect { item.mark_delivered!(user: actor, **delivery(on: Date.new(2026, 10, 21), check: item)) }
        .to raise_error(ArgumentError, guard_class::MESSAGES.fetch("evidence_conflict"))
    end

    it "refuses and undoes a prior-period receipt whose work would move the clock" do
      fence!
      item = check_item(prior_period, "6001")
      item.mark_printed!(user: actor)
      allow(guard_class).to receive(:clock_fingerprint).and_return("before", "after")

      expect { item.mark_delivered!(user: actor, **delivery(check: item)) }
        .to raise_error(ArgumentError, guard_class::MESSAGES.fetch("legacy_clock_reopen_forbidden"))
      expect(item.check_events.deliveries).to be_empty
    end

    it "leaves native-period checks and companies without a native_active fence unguarded" do
      fence!
      native_item = check_item(native_period, "6002")
      native_item.mark_printed!(user: actor)
      expect(native_item.mark_delivered!(user: actor, **delivery(on: Date.new(2026, 11, 5), check: native_item))).to include(already_delivered: false)
      expect(ledger).to be_empty

      other = create(:company, next_check_number: 7001)
      period = create(:pay_period, :committed, company: other, start_date: prior_period.start_date, end_date: prior_period.end_date, pay_date: prior_period.pay_date)
      plain = create(:payroll_item, :with_check, pay_period: period, employee: create(:employee, company: other), check_number: "7001", net_pay: 960)
      other_actor = create(:user, company: other, organization: other.organization, role: "admin")
      plain.mark_printed!(user: other_actor)
      expect(plain.mark_delivered!(user: other_actor, **delivery(check: plain))).to include(already_delivered: false)
      expect(plain.mark_delivered!(user: other_actor, **delivery(on: Date.new(2026, 10, 21), check: plain))).to include(already_delivered: true)
      expect(AuditLog.where(company_id: other.id, record_type: guard_class::LEDGER_RECORD_TYPE)).to be_empty
    end

    %w[legacy_only activating_native rolling_back_to_legacy].each do |state|
      it "is unguarded while the fence is #{state}" do
        fence!(state: state)
        item = check_item(prior_period, "6003")
        item.mark_printed!(user: actor)
        expect(item.mark_delivered!(user: actor, **delivery(check: item))).to include(already_delivered: false)
        expect(item.mark_delivered!(user: actor, **delivery(on: Date.new(2026, 10, 21), check: item))).to include(already_delivered: true)
        expect(ledger).to be_empty
      end
    end
  end

  describe "check void (PayrollItem#void!)" do
    let(:reason) { "Paper jam destroyed the physical check" }

    it "records a prior-period void as a cancellation that retires that check's instrument key" do
      fence!
      item = check_item(prior_period, "6001")

      event = item.void!(user: actor, reason: reason)

      expect(event).to have_attributes(event_type: "voided", check_number: "6001")
      expect(item.reload).to be_voided
      completed = ledger.find { |row| row.metadata["phase"] == "completed" }
      expect(completed.metadata).to include("action_type" => "cancellation", "target_obligation_key" => "payroll_item:#{item.id}",
        "target_payment_key_sha256" => guard_class.key_digest(described_class.payment_key([ item.id, "check", "6001" ])))
      expect(completed.metadata.fetch("outcome")).to include("status" => "cancelled", "cancellation_id" => event.id)
      expect { item.void!(user: actor, reason: reason) }.to raise_error(ArgumentError, "Already voided")
      expect(ledger.count).to eq(2)
    end

    it "voids a native-period check and a check without a fence exactly as before" do
      fence!
      native_item = check_item(native_period, "6002")
      native_item.void!(user: actor, reason: reason)
      expect(native_item.reload).to be_voided
      expect(ledger).to be_empty
    end
  end

  describe "lock order" do
    let(:reason) { "Paper jam destroyed the physical check" }

    before { fence! }

    it "refuses to run without the company lock, even with no fence work to do" do
      expect do
        ApplicationRecord.transaction do
          described_class.call(company: company, period: prior_period, action_type: "receipt", obligation_key: "payroll_item:1",
            key_parts: [ "x" ], evidence_sha256: "a" * 64, outcome: ->(_value) { {} }, replay: ->(_outcome) { nil }) { :ran }
        end
      end.to raise_error(described_class::LockOrderError)
    end

    it "locks Organization and Company before the paycheck and the fence on check delivery" do
      item = check_item(prior_period, "6001")
      item.mark_printed!(user: actor)
      trace = row_lock_trace { item.mark_delivered!(user: actor, **delivery(check: item)) }
      expect_company_locked_first(trace, "payroll_items")
      expect(ledger.size).to eq(2)
    end

    it "locks Organization and Company before the paycheck and the fence on check void" do
      item = check_item(prior_period, "6001")
      trace = row_lock_trace { item.void!(user: actor, reason: reason) }
      expect_company_locked_first(trace, "payroll_items")
      expect(ledger.size).to eq(2)
    end

    it "takes the lock even for a company without a fence, without writing to the ledger" do
      other = create(:company, next_check_number: 7001)
      period = create(:pay_period, :committed, company: other, start_date: prior_period.start_date, end_date: prior_period.end_date, pay_date: prior_period.pay_date)
      item = create(:payroll_item, :with_check, pay_period: period, employee: create(:employee, company: other), check_number: "7001", net_pay: 960)
      trace = row_lock_trace { item.void!(user: create(:user, company: other, organization: other.organization, role: "admin"), reason: reason) }
      expect(trace.index("companies")).to be < trace.index("payroll_items")
      expect(AuditLog.where(company_id: other.id, record_type: guard_class::LEDGER_RECORD_TYPE)).to be_empty
    end
  end

  describe "a correction payment and its cancellation" do
    it "blocks a second live payment, retires the cancelled one and then allows its replacement" do
      fence!
      item = check_item(prior_period, "6001")
      attempt = lambda do |parts|
        described_class.call(company: company, period: prior_period, action_type: "correction", obligation_key: "payroll_item:#{item.id}",
          key_parts: parts, evidence_sha256: "d" * 64, outcome: ->(_value) { { "status" => "applied" } }, replay: ->(_outcome) { :replayed }) { :ran }
      end
      cancel = lambda do |parts|
        described_class.call(company: company, period: prior_period, action_type: "cancellation", obligation_key: "payroll_item:#{item.id}",
          key_parts: [ "cancel", *parts ], payment_key_parts: parts, evidence_sha256: "e" * 64,
          outcome: ->(_value) { { "status" => "cancelled" } }, replay: ->(_outcome) { :replayed }) { :cancelled }
      end

      locked = ->(work, parts) { described_class.with_company_lock(company) { work.call(parts) } }

      expect(locked.call(attempt, [ "first" ])).to eq(:ran)
      expect(locked.call(attempt, [ "first" ])).to eq(:replayed)
      expect { locked.call(attempt, [ "second" ]) }.to raise_error(ArgumentError, guard_class::MESSAGES.fetch("duplicate_payment_blocked"))
      expect(locked.call(cancel, [ "first" ])).to eq(:cancelled)
      expect(locked.call(attempt, [ "second" ])).to eq(:ran)
      expect(guard_class.for_active_cutover(company).payment_started?("payroll_item:#{item.id}", described_class.payment_key([ "first" ]))).to be(true)
    end
  end
end
