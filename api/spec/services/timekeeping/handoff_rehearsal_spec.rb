# frozen_string_literal: true

require "rails_helper"

# p3.17 (#890): Rehearse open obligations and a scheduled clock handoff.
# Covers all 6 release-blocking checks, hard-gate integration with p3.16
# PeriodOwnershipFence::Transitions, clearance digest staleness, and the
# repeatable non-mutating end-to-end rehearsal drill on Harbor Finch Demo.
RSpec.describe Timekeeping::HandoffRehearsal do
  include ActiveSupport::Testing::TimeHelpers
  include PeriodOwnershipFenceHelpers
  include ExternalWorkforceHistoryHelpers

  let(:guam) { Time.find_zone!("Pacific/Guam") }
  let(:organization) { create(:organization) }
  let!(:company) { aire_demo_company(name: "Harbor Finch Demo", organization: organization) }
  let!(:admin) { create(:user, role: :org_admin, organization: organization, company: company) }
  let!(:employee) { create(:employee, company: company, first_name: "Ana", last_name: "Cruz") }
  let(:effective_on) { Date.new(2026, 12, 16) }
  let!(:legacy_period) do
    create(:pay_period, company: company, start_date: Date.new(2026, 12, 1), end_date: Date.new(2026, 12, 15),
      pay_date: Date.new(2026, 12, 20), status: "committed", committed_at: guam.local(2026, 12, 10, 8, 0),
      committed_by_id: admin.id)
  end
  let!(:native_draft) do
    create(:pay_period, company: company, start_date: Date.new(2026, 12, 16), end_date: Date.new(2026, 12, 31),
      pay_date: Date.new(2027, 1, 5), status: "draft")
  end

  before do
    travel_to(guam.local(2026, 12, 10, 9, 0))
    enable_fence_switches!(company, admin)
  end

  after { travel_back }

  def with_tenant(&block)
    TenantScope.with_company(company.id, &block)
  end

  def runner
    described_class::Runner.new(company: company, authorize: ->(_locked) { admin })
  end

  def fence_transitions
    Timekeeping::PeriodOwnershipFence::Transitions.new(company: company, authorize: ->(_locked) { admin })
  end

  def create_verified_snapshot!(record_specs:)
    manifest = { "contract_version" => 1, "source_system" => "aire" }
    manifest_canonical = ExternalWorkforceHistory::Contract.canonical_json(manifest)
    manifest_sha = ExternalWorkforceHistory::Contract.sha256(manifest_canonical)

    snapshot = ExternalWorkforceSnapshot.create!(
      company_id: company.id, source_system: "aire", snapshot_key: "snap_#{SecureRandom.hex(4)}",
      contract_version: 1, status: "in_progress", bundle_sha256: manifest_sha,
      manifest_canonical: manifest_canonical, manifest_sha256: manifest_sha,
      expected_record_count: record_specs.size,
      started_by_user: admin, last_attempt_at: Time.current
    )
    records = record_specs.map do |spec|
      canonical = ExternalWorkforceHistory::Contract.canonical_json(spec[:payload])
      sha = ExternalWorkforceHistory::Contract.sha256(canonical)
      ExternalWorkforceSnapshotRecord.create!(
        company_id: company.id, snapshot_id: snapshot.id, source_system: "aire",
        record_type: spec[:record_type] || "payroll_batch_exclusion", source_id: spec[:source_id],
        canonical_payload: canonical, payload_sha256: sha, payload_bytesize: canonical.bytesize, chunk_index: 0
      )
    end
    snapshot.update!(status: "completed", completed_at: Time.current)
    snapshot.update!(status: "verified", verified_at: Time.current, verified_by_user: admin)
    [ snapshot, records ]
  end

  def create_obligation!(snapshot:, record:, **attrs)
    defaults = {
      company_id: company.id,
      external_workforce_snapshot: snapshot,
      snapshot_record: record,
      source_system: "aire",
      obligation_kind: "open_settlement_case",
      source_record_type: record.record_type,
      source_record_id: "#{record.record_type}:#{record.source_id}",
      raw_source_id: record.source_id,
      employee: employee,
      pay_period: legacy_period,
      work_period_start: legacy_period.start_date,
      work_period_end: legacy_period.end_date,
      original_work_date: Date.new(2026, 12, 15),
      action_due_on: Date.new(2026, 12, 22),
      obligation_status: "open",
      destination_kind: "unassigned",
      hours: BigDecimal("4.00"),
      amount_cents: 8800,
      original_checksum: record.payload_sha256,
      recomputed_checksum: record.payload_sha256,
      checksum_status: "verified",
      disposition: "converted",
      reconciliation_status: "reconciled",
      evidence_summary: { "owner_user_id" => admin.id, "owner_label" => admin.name },
      payment_authority: false,
      read_only_evidence: true,
      reconciled_at: Time.current
    }
    ExternalWorkforcePayrollObligation.create!(defaults.merge(attrs))
  end

  describe "1. unexplained difference blocks the switch" do
    it "blocks on unexplained shadow diff and checksum-mismatched obligation, stops p3.16 activation, and clears once resolved" do
      with_tenant do
        snapshot, (record,) = create_verified_snapshot!(record_specs: [ { source_id: "diff_1", payload: { "id" => "diff_1" } } ])
        obligation = create_obligation!(
          snapshot: snapshot, record: record,
          obligation_status: "pending_review",
          checksum_status: "mismatch",
          recomputed_checksum: ExternalWorkforceHistory::Contract.sha256("tampered"),
          disposition: "checksum_mismatch",
          reconciliation_status: "checksum_mismatch"
        )

        # Evaluate records blocked outcome and no clearance digest.
        result = runner.evaluate!(
          request_id: SecureRandom.uuid,
          native_effective_on: effective_on.iso8601,
          reason: "Check unexplained differences",
          shadow_differences: [ { "item_key" => "shadow_hours_1", "hours_diff" => "2.25", "amount_cents_diff" => 4500, "explained" => false } ]
        )
        expect(result.rehearsal.outcome).to eq("blocked")
        expect(result.rehearsal.clearance_digest).to be_nil
        expect(result.rehearsal.blocking_codes).to include("unexplained_difference")
        expect(result.rehearsal.disburses_money).to be(false)

        # Hard gate: p3.16 begin_activation MUST be stopped!
        expect do
          fence_transitions.begin_activation(
            request_id: SecureRandom.uuid,
            native_effective_on: effective_on.iso8601,
            expected_generation: 0,
            reason: "Attempt activation with unexplained difference"
          )
        end.to raise_error(Timekeeping::PeriodOwnershipFence::Error) do |error|
          expect(error.code).to eq("handoff_readiness_blocked")
          expect(error.details[:blocking_codes]).to include("unexplained_difference")
        end
        expect(Timekeeping::PeriodOwnershipFence.fence_for(company)).to be_nil

        # Resolve the obligation mismatch and explain the shadow difference -> gate clears.
        obligation.update!(
          obligation_status: "settled",
          checksum_status: "verified",
          recomputed_checksum: obligation.original_checksum,
          disposition: "converted",
          reconciliation_status: "reconciled"
        )
        cleared = runner.evaluate!(
          request_id: SecureRandom.uuid,
          native_effective_on: effective_on.iso8601,
          reason: "Re-evaluate after resolving difference",
          shadow_differences: [ {
            "item_key" => "shadow_hours_1", "hours_diff" => "2.25", "amount_cents_diff" => 4500,
            "explained" => true, "disposition" => "explained_rounding", "owner_label" => admin.name
          } ]
        )
        expect(cleared.rehearsal.outcome).to eq("cleared")
        expect(cleared.rehearsal.clearance_digest).to match(/\A[0-9a-f]{64}\z/)
      end
    end
  end

  describe "2. undelivered payment blocks the switch" do
    it "blocks on open payment attestation obligation and unconfirmed direct deposit item, then clears with delivery proof" do
      with_tenant do
        snapshot, (record,) = create_verified_snapshot!(record_specs: [ { source_id: "pay_1", payload: { "id" => "pay_1" } } ])
        attestation_ob = create_obligation!(
          snapshot: snapshot, record: record,
          obligation_kind: "pending_payment_attestation",
          obligation_status: "open"
        )
        dd_item = create(:payroll_item, pay_period: legacy_period, employee: employee, company: company,
          payment_delivery_method: "direct_deposit", net_pay: BigDecimal("950.00"), voided: false)

        eval_blocked = described_class::ReadinessEvaluator.evaluate(company: company, native_effective_on: effective_on)
        expect(eval_blocked.blocked?).to be(true)
        expect(eval_blocked.blocking_codes).to include("undelivered_payment")
        item_keys = eval_blocked.items.select { |i| i[:blocking] }.map { |i| i[:item_key] }
        expect(item_keys).to include("obligation_undelivered:#{attestation_ob.id}", "payroll_item_undelivered:#{dd_item.id}")

        # Hard gate stops activation.
        expect do
          fence_transitions.begin_activation(
            request_id: SecureRandom.uuid,
            native_effective_on: effective_on.iso8601,
            expected_generation: 0,
            reason: "Attempt activation with undelivered payment"
          )
        end.to raise_error(Timekeeping::PeriodOwnershipFence::Error) { |e| expect(e.code).to eq("handoff_readiness_blocked") }

        # Provide method-appropriate settlement evidence: settle obligation + confirm direct deposit.
        attestation_ob.update!(obligation_status: "settled")
        DirectDepositPaymentConfirmation.create!(
          payroll_item: dd_item, user: admin,
          bank_reference: "ACH-20261210-01", settled_on: Date.new(2026, 12, 10)
        )

        eval_cleared = described_class::ReadinessEvaluator.evaluate(company: company, native_effective_on: effective_on)
        expect(eval_cleared.cleared?).to be(true)
        expect(eval_cleared.blocking_count).to eq(0)
      end
    end
  end

  describe "3. delayed legacy receipt blocks until accounted and keeps pre-boundary completion open" do
    it "blocks on pending delayed receipt obligation, clears once accounted, and verifies legacy period remains open after activation" do
      with_tenant do
        snapshot, (record,) = create_verified_snapshot!(record_specs: [ { source_id: "rcpt_1", payload: { "id" => "rcpt_1" } } ])
        delayed_ob = create_obligation!(
          snapshot: snapshot, record: record,
          obligation_kind: "open_settlement_case",
          obligation_status: "pending_evidence",
          evidence_summary: { "owner_user_id" => admin.id, "owner_label" => admin.name, "delayed_receipt" => true }
        )

        blocked = described_class::ReadinessEvaluator.evaluate(company: company, native_effective_on: effective_on)
        expect(blocked.blocked?).to be(true)
        expect(blocked.blocking_codes).to include("delayed_receipt")

        # Complete/account for the delayed receipt -> gate clears.
        delayed_ob.update!(obligation_status: "settled")
        cleared = runner.evaluate!(
          request_id: SecureRandom.uuid,
          native_effective_on: effective_on.iso8601,
          reason: "Delayed receipt accounted"
        )
        expect(cleared.rehearsal.outcome).to eq("cleared")
        expect(cleared.rehearsal.summary.dig("invariants", "pre_boundary_legacy_completion_open")).to be(true)

        # Activate fence and verify pre-boundary legacy completion stays OPEN without reopening native period!
        begun = fence_transitions.begin_activation(
          request_id: SecureRandom.uuid,
          native_effective_on: effective_on.iso8601,
          expected_generation: 0,
          reason: "Activate after delayed receipt cleared",
          clearance_digest: cleared.rehearsal.clearance_digest
        )
        completed = fence_transitions.complete_activation(
          request_id: SecureRandom.uuid,
          expected_generation: begun.fence.activation_generation,
          external_fence_verification: nil,
          reason: "Complete activation",
          clearance_digest: cleared.rehearsal.clearance_digest
        )
        expect(completed.fence.state).to eq("native_active")
        expect(Timekeeping::PeriodOwnershipFence.external_block(pay_period: legacy_period)).to be_nil
        expect(Timekeeping::PeriodOwnershipFence.external_block(pay_period: native_draft)).to be_present
      end

      # Also verify pending AirePayrollEvent blocks as delayed_receipt until verified!
      non_demo = create(:company, organization: organization, demo: false, payroll_environment: "live")
      source = TenantScope.with_company(non_demo.id) do
        TimeTrackingSource.new(
          company: non_demo, name: "AIRE Event Source", source_type: "aire_services",
          base_url: "https://time.example.com", shared_secret: "event-shared-secret", active: true,
          cutoff_enforcement_starts_on: Date.new(2026, 10, 1)
        ).tap { |s| s.save!(validate: false) }
      end
      nd_legacy = create(:pay_period, company: non_demo, start_date: Date.new(2026, 12, 1), end_date: Date.new(2026, 12, 15),
        pay_date: Date.new(2026, 12, 20), status: "draft")
      TenantScope.with_company(non_demo.id) do
        cal = AirePayrollCalendarPeriod.create!(company: non_demo, time_tracking_source: source, pay_period: nd_legacy)
        pub = AirePayrollCalendarPublication.create!(
          aire_payroll_calendar_period: cal, schedule_version: 1, publication_id: SecureRandom.uuid,
          payload: { "cutoff_at" => "2026-12-14T23:59:00Z" },
          payload_checksum: ExternalWorkforceHistory::Contract.sha256("legacy-pub"),
          delivery_status: "delivered", delivered_at: Time.current, created_by: admin
        )
        event = AirePayrollEvent.create!(
          aire_payroll_calendar_period: cal, aire_payroll_calendar_publication: pub, time_tracking_source: source,
          event_id: SecureRandom.uuid, event_type: "payroll_batch.finalized", occurred_at: Time.current,
          payroll_batch_id: "batch_legacy_delayed_1", payload: { "batch" => 1 },
          payload_checksum: ExternalWorkforceHistory::Contract.sha256("evt-1"),
          payroll_batch_checksum: ExternalWorkforceHistory::Contract.sha256("batch-1"),
          verification_status: "pending"
        )
        ev_blocked = described_class::ReadinessEvaluator.evaluate(company: non_demo, native_effective_on: effective_on)
        expect(ev_blocked.blocked?).to be(true)
        expect(ev_blocked.blocking_codes).to include("delayed_receipt")

        event.update!(verification_status: "verified", verified_at: Time.current)
        ev_cleared = described_class::ReadinessEvaluator.evaluate(company: non_demo, native_effective_on: effective_on)
        expect(ev_cleared.cleared?).to be(true)
      end
    end
  end

  describe "4. precreated Payroll draft is pinned and external claim is refused" do
    it "pins precreated native drafts, refuses boundary-spanning periods, and proves external writers cannot claim the draft" do
      with_tenant do
        pinned = runner.pin_precreated_drafts!(
          request_id: SecureRandom.uuid,
          native_effective_on: effective_on.iso8601,
          reason: "Pin Dec 16 draft to native timekeeping"
        )
        expect(pinned[:pinned_count]).to eq(1)
        expect(pinned[:pinned_drafts].first).to include(
          "pay_period_id" => native_draft.id,
          "pinned_source" => "native_timekeeping",
          "external_claim_refused_code" => "period_owned_by_native_timekeeping"
        )

        # Activate fence and prove external writer is refused on the precreated draft.
        begun = fence_transitions.begin_activation(
          request_id: SecureRandom.uuid,
          native_effective_on: effective_on.iso8601,
          expected_generation: 0,
          reason: "Activate fence for pinned draft"
        )
        expect do
          Timekeeping::PeriodOwnershipFence.require_external_writable!(pay_period: native_draft)
        end.to raise_error(Timekeeping::PeriodOwnershipFence::PeriodOwnedByNative) do |err|
          expect(err.code).to eq("period_owned_by_native_timekeeping")
        end

        # Boundary-spanning period blocks evaluation.
        fence_transitions.begin_rollback(request_id: SecureRandom.uuid, expected_generation: begun.fence.activation_generation, reason: "Roll back")
        fence_transitions.complete_rollback(request_id: SecureRandom.uuid, expected_generation: begun.fence.activation_generation + 1, reason: "Complete rollback")

        create(:pay_period, company: company, start_date: Date.new(2026, 12, 10), end_date: Date.new(2026, 12, 24),
          pay_date: Date.new(2026, 12, 30), status: "draft")
        spanning_eval = described_class::ReadinessEvaluator.evaluate(company: company, native_effective_on: effective_on)
        expect(spanning_eval.blocked?).to be(true)
        expect(spanning_eval.blocking_codes).to include("boundary_overlaps_pay_period")
      end
    end
  end

  describe "5. published external calendar cannot claim native period & cutoff carry is verified" do
    it "detects already-published external calendar covering native dates, proves fence refuses it, and blocks unresolved cutoff carry conflicts" do
      # Use a non-demo company for the AirePayrollCalendarPeriod FK (since demo companies cannot hold a TimeTrackingSource)
      # to test ReadinessEvaluator's published_calendar check directly against real AirePayrollCalendarPeriod & Publication rows!
      non_demo = create(:company, organization: organization, demo: false, payroll_environment: "live")
      source = TenantScope.with_company(non_demo.id) do
        TimeTrackingSource.new(
          company: non_demo, name: "AIRE Calendar Source", source_type: "aire_services",
          base_url: "https://time.example.com", shared_secret: "calendar-shared-secret", active: true,
          cutoff_enforcement_starts_on: Date.new(2026, 10, 1)
        ).tap { |s| s.save!(validate: false) }
      end
      non_demo_native = create(:pay_period, company: non_demo, start_date: effective_on, end_date: Date.new(2026, 12, 31),
        pay_date: Date.new(2027, 1, 5), status: "draft")

      TenantScope.with_company(non_demo.id) do
        cal_period = AirePayrollCalendarPeriod.create!(company: non_demo, time_tracking_source: source, pay_period: non_demo_native)
        pub = AirePayrollCalendarPublication.create!(
          aire_payroll_calendar_period: cal_period,
          schedule_version: 1,
          publication_id: SecureRandom.uuid,
          payload: { "cutoff_at" => "2026-12-28T23:59:00Z" },
          payload_checksum: ExternalWorkforceHistory::Contract.sha256("pub-1"),
          delivery_status: "delivered",
          delivered_at: Time.current,
          created_by: admin
        )
        TimekeepingCutoff.create!(company_id: non_demo.id, pay_period_id: non_demo_native.id, cutoff_source: "policy", notice_version: 1)

        eval_result = described_class::ReadinessEvaluator.evaluate(company: non_demo, native_effective_on: effective_on)
        expect(eval_result.cleared?).to be(true)
        cal_item = eval_result.items.find { |i| i[:item_key] == "published_calendar:#{cal_period.id}" }
        expect(cal_item).to include(
          check_code: "published_calendar",
          status: "fenced",
          blocking: false,
          evidence_checksum: pub.payload_checksum
        )
        expect(cal_item[:details]).to include(
          "external_claim_refused_code" => "period_owned_by_native_timekeeping",
          "carried_cutoff_present" => true
        )

        # Undelivered pending publication on native period blocks before fence is up!
        AirePayrollCalendarPublication.create!(
          aire_payroll_calendar_period: cal_period,
          schedule_version: 2,
          publication_id: SecureRandom.uuid,
          payload: { "cutoff_at" => "2026-12-29T23:59:00Z" },
          payload_checksum: ExternalWorkforceHistory::Contract.sha256("pub-2"),
          delivery_status: "pending",
          next_delivery_attempt_at: 5.minutes.from_now,
          created_by: admin
        )
        pending_eval = described_class::ReadinessEvaluator.evaluate(company: non_demo, native_effective_on: effective_on)
        expect(pending_eval.blocked?).to be(true)
        expect(pending_eval.blocking_codes).to include("published_calendar")
      end
    end
  end

  describe "6. legacy owed item routed forward preserves evidence, Guam deadline, owner & single timely paying path" do
    it "verifies a valid routed-forward obligation and blocks missed Guam deadline or duplicate paying paths" do
      with_tenant do
        snapshot, (rec1, rec2) = create_verified_snapshot!(
          record_specs: [
            { source_id: "route_1", payload: { "id" => "route_1", "hours" => "4.00" } },
            { source_id: "route_2", payload: { "id" => "route_2", "hours" => "4.00" } }
          ]
        )

        # Valid routed-forward item: original work_date Dec 15 (< Dec 16), routed to
        # native_draft (pay_date Jan 5) with explicit timely action_due_on Jan 5,
        # verified checksum, owner present, single paying path.
        routed = create_obligation!(
          snapshot: snapshot, record: rec1,
          obligation_kind: "excluded_hours_obligation",
          obligation_status: "routed_to_next_period",
          target_pay_period: native_draft,
          destination_kind: "regular",
          action_due_on: Date.new(2027, 1, 5)
        )

        eval_ok = described_class::ReadinessEvaluator.evaluate(company: company, native_effective_on: effective_on)
        expect(eval_ok.cleared?).to be(true)
        item = eval_ok.items.find { |i| i[:item_key] == "routed_obligation:#{routed.id}" }
        expect(item).to include(
          check_code: "legacy_item_routed_forward",
          status: "verified",
          blocking: false,
          paying_path: "native_next_regular",
          paying_path_count: 1,
          deadline_on: Date.new(2027, 1, 5),
          evidence_checksum: routed.original_checksum,
          owner_user_id: admin.id
        )
        expect(eval_ok.invariants).to include(
          "all_routed_items_single_timely_path" => true,
          "all_routed_items_preserve_evidence_and_deadline" => true
        )

        # Duplicate open obligation for same employee + work_date -> double-pay risk MUST block!
        dup = create_obligation!(
          snapshot: snapshot, record: rec2,
          obligation_kind: "excluded_hours_obligation",
          obligation_status: "routed_to_next_period",
          target_pay_period: native_draft,
          destination_kind: "regular",
          action_due_on: Date.new(2027, 1, 5)
        )
        eval_dup = described_class::ReadinessEvaluator.evaluate(company: company, native_effective_on: effective_on)
        expect(eval_dup.blocked?).to be(true)
        expect(eval_dup.blocking_codes).to include("legacy_item_routed_forward")
        dup_item = eval_dup.items.find { |i| i[:item_key] == "routed_obligation:#{routed.id}" }
        expect(dup_item[:paying_path]).to eq("conflict_multiple_paths")
        expect(dup_item[:paying_path_count]).to eq(2)

        # Supersede duplicate, then tighten deadline to Guam 7-day statutory deadline (Dec 22)
        # while target pay_date is Jan 5 -> MUST block (needs timely corrective paycheck)!
        dup.update!(obligation_status: "superseded")
        routed.update!(action_due_on: Date.new(2026, 12, 22))
        eval_late = described_class::ReadinessEvaluator.evaluate(company: company, native_effective_on: effective_on)
        expect(eval_late.blocked?).to be(true)
        late_item = eval_late.items.find { |i| i[:item_key] == "routed_obligation:#{routed.id}" }
        expect(late_item[:details]["failures"]).to include("misses_guam_wage_deadline")
      end
    end
  end

  describe "stale clearance digest and defense in depth on complete_activation" do
    it "refuses a stale clearance_digest when inventory changes and records activation_refused if a blocker arrives before complete_activation" do
      with_tenant do
        cleared = runner.evaluate!(
          request_id: SecureRandom.uuid,
          native_effective_on: effective_on.iso8601,
          reason: "Initial clearance"
        )
        expect(cleared.rehearsal.clearance_digest).to be_present

        # Begin activation succeeds with valid clearance.
        begun = fence_transitions.begin_activation(
          request_id: SecureRandom.uuid,
          native_effective_on: effective_on.iso8601,
          expected_generation: 0,
          reason: "Begin activation",
          clearance_digest: cleared.rehearsal.clearance_digest
        )

        # Now an undelivered payment obligation appears before complete_activation!
        snapshot, (record,) = create_verified_snapshot!(record_specs: [ { source_id: "late_blocker", payload: { "id" => "late_blocker" } } ])
        create_obligation!(snapshot: snapshot, record: record, obligation_kind: "pending_payment_attestation", obligation_status: "open")

        expect do
          fence_transitions.complete_activation(
            request_id: SecureRandom.uuid,
            expected_generation: begun.fence.activation_generation,
            external_fence_verification: nil,
            reason: "Try completing activation after blocker arrived",
            clearance_digest: cleared.rehearsal.clearance_digest
          )
        end.to raise_error(Timekeeping::PeriodOwnershipFence::Error) { |e| expect(e.code).to eq("handoff_readiness_blocked") }

        # Fence stays safely in activating_native and recorded an activation_refused event!
        fence = Timekeeping::PeriodOwnershipFence.fence_for(company)
        expect(fence.state).to eq("activating_native")
        expect(fence.events.newest_first.first).to have_attributes(
          event_type: "activation_refused", outcome: "refused", refusal_code: "handoff_readiness_blocked"
        )
      end
    end
  end

  describe "end-to-end repeatable rehearsal runner on Harbor Finch Demo" do
    it "walks failing checks -> resolution & pinning -> fence activation -> post-activation proof -> rollback without mutating live state or sending email" do
      ActionMailer::Base.deliveries.clear

      result = with_tenant do
        runner.run_end_to_end_rehearsal!(
          request_id: SecureRandom.uuid,
          native_effective_on: effective_on.iso8601,
          reason: "Harbor Finch scheduled Dec 16 handoff rehearsal",
          include_rollback: true
        )
      end

      expect(result.replayed).to be(false)
      expect(result.rehearsal).to have_attributes(
        mode: "rehearsal_e2e",
        rehearsal_only: true,
        disburses_money: false,
        outcome: "cleared",
        blocking_count: 0
      )
      expect(result.rehearsal.clearance_digest).to match(/\A[0-9a-f]{64}\z/)

      # Phase A: failing checks stopped the switch!
      phase_a = result.phases.fetch("phase_a_failing_checks")
      expect(phase_a["outcome"]).to eq("blocked")
      expect(phase_a["blocking_codes"]).to include("unexplained_difference", "undelivered_payment", "delayed_receipt")
      expect(phase_a["switch_stopped"]).to be(true)
      expect(phase_a["switch_stopped_code"]).to eq("handoff_readiness_blocked")

      # Phase B: resolution + precreated draft pinned + routed-forward item verified with 1 timely paying path!
      phase_b = result.phases.fetch("phase_b_cleared_gate")
      expect(phase_b["outcome"]).to eq("cleared")
      expect(phase_b["precreated_draft_pinned"]).to be(true)
      expect(phase_b["routed_forward_verified"]).to be(true)
      expect(phase_b["routed_forward_paying_path_count"]).to eq(1)
      expect(phase_b["routed_forward_evidence_checksum"]).to match(/\A[0-9a-f]{64}\z/)

      # Phase C: real p3.16 activation + post-activation fence verification!
      phase_c = result.phases.fetch("phase_c_activation_and_fence_proof")
      expect(phase_c).to include(
        "activated_state" => "native_active",
        "prior_calendar_refused_on_native_draft" => true,
        "prior_calendar_refusal_code" => "period_owned_by_native_timekeeping",
        "delayed_legacy_receipt_path_open" => true,
        "native_clock_open_on_effective_date" => true,
        "native_clock_blocked_on_legacy_date" => true
      )

      # Phase D: rollback rehearsal returned cleanly to legacy_only with release checksum!
      phase_d = result.phases.fetch("phase_d_rollback_rehearsal")
      expect(phase_d).to include(
        "rolled_back_state" => "legacy_only",
        "external_release_checksum_present" => true
      )

      # Savepoint rolled back cleanly: live fence, snapshots, obligations, and emails are untouched!
      with_tenant do
        expect(Timekeeping::PeriodOwnershipFence.fence_for(company)).to be_nil
        expect(ExternalWorkforceSnapshot.where(company_id: company.id)).to be_empty
        expect(ExternalWorkforcePayrollObligation.where(company_id: company.id)).to be_empty
      end
      expect(ActionMailer::Base.deliveries).to be_empty
    end
  end
end
