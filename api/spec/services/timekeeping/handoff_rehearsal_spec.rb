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

    # A paper check counts once it was recorded as issued under the number it has now.
    describe "a paper check" do
      def paper_check!(**attrs)
        create(:payroll_item, pay_period: legacy_period, employee: employee, company: company, payment_delivery_method: "paper_check",
          net_pay: BigDecimal("800.00"), voided: false, check_number: "5001", **attrs)
      end

      def issued!(item, number)
        CheckEvent.insert_all!([ { payroll_item_id: item.id, company_id: company.id, event_type: "delivered", check_number: number,
          effective_on: Date.new(2026, 12, 10) } ])
      end

      def undelivered(item)
        described_class::ReadinessEvaluator.evaluate(company: company, native_effective_on: effective_on).items
          .find { |row| row[:item_key] == "payroll_item_undelivered:#{item.id}" }
      end

      it "passes when it was prepared here and recorded as issued, without ever being printed here" do
        with_tenant do
          item = paper_check!(check_printed_at: nil)
          issued!(item, "5001")
          expect(undelivered(item)).to be_nil
          expect(described_class::ReadinessEvaluator.evaluate(company: company, native_effective_on: effective_on).cleared?).to be(true)
        end
      end

      it "blocks when it was only printed" do
        with_tenant do
          item = paper_check!(check_printed_at: Time.current)
          expect(undelivered(item)).to include(blocking: true)
          expect(undelivered(item)[:details]).to include("check_status" => "printed", "has_check_printed_at" => true)
        end
      end

      it "blocks when it was issued under an old number and then renumbered" do
        with_tenant do
          item = paper_check!(check_printed_at: Time.current)
          issued!(item, "5001")
          item.update_columns(check_number: "5002")
          expect(undelivered(item)).to include(blocking: true)
          issued!(item, "5002")
          expect(undelivered(item)).to be_nil
        end
      end

      it "leaves direct deposit as it was: only a confirmed deposit counts" do
        with_tenant do
          item = create(:payroll_item, pay_period: legacy_period, employee: employee, company: company,
            payment_delivery_method: "direct_deposit", net_pay: BigDecimal("950.00"), voided: false)
          expect(undelivered(item)).to include(blocking: true)
          DirectDepositPaymentConfirmation.create!(payroll_item: item, user: admin, bank_reference: "ACH-20261210-02",
            settled_on: Date.new(2026, 12, 10))
          expect(undelivered(item)).to be_nil
        end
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
    it "retains unresolved cutoff blockers across runs and includes conflicts on the latest receipt" do
      with_tenant do
        snapshot, records = create_verified_snapshot!(record_specs: [
          { record_type: "payroll_calendar_period_revision", source_id: "401", payload: { "id" => 401 } }
        ])
        record = records.first
        attrs = { company: company, snapshot: snapshot, source_system: "aire", actor_user: admin,
                  input_sha256: record.payload_sha256, created_at: Time.current }
        first = ExternalWorkforceCutoffCarryRun.create!(attrs)
        ExternalWorkforceCutoffCarryRecord.create!(
          company: company, snapshot: snapshot, snapshot_record: record, source_system: "aire",
          record_type: record.record_type, source_id: record.source_id, payload_sha256: record.payload_sha256,
          first_run: first, last_run: first, attempts: 1, disposition: "unresolved", reason_code: "unmapped_actor"
        )
        latest = ExternalWorkforceCutoffCarryRun.create!(attrs.merge(counts: { "conflicts" => 1 }))

        result = described_class::ReadinessEvaluator.evaluate(company: company, native_effective_on: effective_on)
        expect(result.blocking_codes).to include("published_calendar")
        expect(result.items.pluck(:item_key)).to include("cutoff_carry_conflicts:#{first.id}", "cutoff_carry_conflicts:#{latest.id}")
      end
    end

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

        # Activate fence on non_demo and actively prove BOTH PeriodOwnershipFence
        # and AirePayrollCalendar::Publisher refuse the already-published external
        # calendar with period_owned_by_native_timekeeping!
        fence = TimekeepingPeriodOwnershipFence.create!(
          company_id: non_demo.id,
          native_effective_on: effective_on,
          state: "activating_native",
          activation_generation: 1,
          time_tracking_source: source,
          external_source_key: source.source_type,
          fence_nonce: SecureRandom.hex(16),
          native_fenced_at: Time.current,
          updated_by_user: admin
        )
        expect(fence).to be_enforcing

        expect do
          Timekeeping::PeriodOwnershipFence.require_external_writable!(pay_period: non_demo_native)
        end.to raise_error(Timekeeping::PeriodOwnershipFence::PeriodOwnedByNative) do |err|
          expect(err.code).to eq("period_owned_by_native_timekeeping")
        end

        expect do
          AirePayrollCalendar::Publisher.new(
            pay_period: non_demo_native,
            source: source,
            actor: admin,
            now: Time.current
          ).publish!
        end.to raise_error(Timekeeping::PeriodOwnershipFence::PeriodOwnedByNative) do |err|
          expect(err.code).to eq("period_owned_by_native_timekeeping")
        end
      end

      # Undelivered pending publication on native period blocks before fence is up!
      # Verify on a fresh unfenced calendar period on another non-demo company.
      non_demo_unfenced = create(:company, organization: organization, demo: false, payroll_environment: "live")
      source2 = TenantScope.with_company(non_demo_unfenced.id) do
        TimeTrackingSource.new(
          company: non_demo_unfenced, name: "AIRE Unfenced Source", source_type: "aire_services",
          base_url: "https://time.example.com", shared_secret: "calendar-shared-secret-2", active: true,
          cutoff_enforcement_starts_on: Date.new(2026, 10, 1)
        ).tap { |s| s.save!(validate: false) }
      end
      nd_native2 = create(:pay_period, company: non_demo_unfenced, start_date: effective_on, end_date: Date.new(2026, 12, 31),
        pay_date: Date.new(2027, 1, 5), status: "draft")
      TenantScope.with_company(non_demo_unfenced.id) do
        cal2 = AirePayrollCalendarPeriod.create!(company: non_demo_unfenced, time_tracking_source: source2, pay_period: nd_native2)
        AirePayrollCalendarPublication.create!(
          aire_payroll_calendar_period: cal2,
          schedule_version: 1,
          publication_id: SecureRandom.uuid,
          payload: { "cutoff_at" => "2026-12-29T23:59:00Z" },
          payload_checksum: ExternalWorkforceHistory::Contract.sha256("pub-2"),
          delivery_status: "pending",
          next_delivery_attempt_at: 5.minutes.from_now,
          created_by: admin
        )
        pending_eval = described_class::ReadinessEvaluator.evaluate(company: non_demo_unfenced, native_effective_on: effective_on)
        expect(pending_eval.blocked?).to be(true)
        expect(pending_eval.blocking_codes).to include("published_calendar")
      end
    end
  end

  describe "6. legacy owed item routed forward preserves evidence, Guam deadline, owner & single timely paying path" do
    it "enforces Guam 7-day statutory deadline even when action_due_on == target.pay_date, verifies timely routing, and blocks duplicates" do
      with_tenant do
        snapshot, (rec1, rec2, rec3, rec4) = create_verified_snapshot!(
          record_specs: [
            { source_id: "route_1", payload: { "id" => "route_1", "hours" => "4.00" } },
            { source_id: "route_2", payload: { "id" => "route_2", "hours" => "4.00" } },
            { source_id: "route_settled", payload: { "id" => "route_settled", "hours" => "4.00" } },
            { source_id: "route_nil_date_1", payload: { "id" => "route_nil_date_1", "hours" => "2.00" } }
          ]
        )

        # B1: action_due_on == native_draft.pay_date (2027-01-05) MUST NOT rubber-stamp
        # a pay date > 7 days after work_period_end (2026-12-15 -> statutory deadline 2026-12-22)!
        routed = create_obligation!(
          snapshot: snapshot, record: rec1,
          obligation_kind: "excluded_hours_obligation",
          obligation_status: "routed_to_next_period",
          target_pay_period: native_draft,
          destination_kind: "regular",
          action_due_on: native_draft.pay_date
        )

        eval_late_stamped = described_class::ReadinessEvaluator.evaluate(company: company, native_effective_on: effective_on)
        expect(eval_late_stamped.blocked?).to be(true)
        late_stamped_item = eval_late_stamped.items.find { |i| i[:item_key] == "routed_obligation:#{routed.id}" }
        expect(late_stamped_item[:deadline_on]).to eq(Date.new(2026, 12, 22))
        expect(late_stamped_item[:details]["failures"]).to include("misses_guam_wage_deadline")

        # Routing to a timely native off-cycle/corrective paycheck period (pay_date Dec 20 <= Dec 22) CLEARS!
        timely_corrective = create(
          :pay_period,
          company: company,
          start_date: effective_on,
          end_date: effective_on + 1.day,
          pay_date: Date.new(2026, 12, 20),
          cycle: "regular",
          run_purpose: "adjustment",
          run_purpose_source: "operator_selected",
          status: "draft"
        )
        routed.update!(
          target_pay_period: timely_corrective,
          destination_kind: "supplemental",
          action_due_on: Date.new(2026, 12, 22)
        )

        eval_ok = described_class::ReadinessEvaluator.evaluate(company: company, native_effective_on: effective_on)
        expect(eval_ok.cleared?).to be(true)
        item = eval_ok.items.find { |i| i[:item_key] == "routed_obligation:#{routed.id}" }
        expect(item).to include(
          check_code: "legacy_item_routed_forward",
          status: "verified",
          blocking: false,
          paying_path: "native_corrective_paycheck",
          paying_path_count: 1,
          deadline_on: Date.new(2026, 12, 22),
          evidence_checksum: routed.original_checksum,
          owner_user_id: admin.id
        )
        expect(eval_ok.invariants).to include(
          "all_routed_items_single_timely_path" => true,
          "all_routed_items_preserve_evidence_and_deadline" => true
        )

        # Earlier action_due_on (Dec 19 < statutory Dec 22) tightens deadline -> blocks pay_date Dec 20!
        routed.update!(action_due_on: Date.new(2026, 12, 19))
        eval_tighter = described_class::ReadinessEvaluator.evaluate(company: company, native_effective_on: effective_on)
        expect(eval_tighter.blocked?).to be(true)
        expect(eval_tighter.items.find { |i| i[:item_key] == "routed_obligation:#{routed.id}" }[:deadline_on]).to eq(Date.new(2026, 12, 19))
        routed.update!(action_due_on: Date.new(2026, 12, 22))

        # Duplicate open obligation for same employee + work_date -> double-pay risk MUST block!
        dup = create_obligation!(
          snapshot: snapshot, record: rec2,
          obligation_kind: "excluded_hours_obligation",
          obligation_status: "routed_to_next_period",
          target_pay_period: timely_corrective,
          destination_kind: "supplemental",
          action_due_on: Date.new(2026, 12, 22)
        )
        eval_dup = described_class::ReadinessEvaluator.evaluate(company: company, native_effective_on: effective_on)
        expect(eval_dup.blocked?).to be(true)
        expect(eval_dup.blocking_codes).to include("legacy_item_routed_forward")
        dup_item = eval_dup.items.find { |i| i[:item_key] == "routed_obligation:#{routed.id}" }
        expect(dup_item[:paying_path]).to eq("conflict_multiple_paths")
        expect(dup_item[:paying_path_count]).to eq(2)

        # SF8: Even when duplicate is SETTLED (already paid in legacy), routed obligation MUST STILL block!
        dup.update!(obligation_status: "settled")
        eval_settled_dup = described_class::ReadinessEvaluator.evaluate(company: company, native_effective_on: effective_on)
        expect(eval_settled_dup.blocked?).to be(true)
        settled_dup_item = eval_settled_dup.items.find { |i| i[:item_key] == "routed_obligation:#{routed.id}" }
        expect(settled_dup_item[:paying_path_count]).to eq(2)
        expect(settled_dup_item[:details]["failures"]).to include("multiple_paying_paths")

        # Marking duplicate superseded clears the double-pay risk.
        dup.update!(obligation_status: "superseded")
        expect(described_class::ReadinessEvaluator.evaluate(company: company, native_effective_on: effective_on).cleared?).to be(true)

        # SF8: When original_work_date is nil, duplicate detection falls back to source reference/ID!
        routed_nil_date = create_obligation!(
          snapshot: snapshot, record: rec3,
          raw_source_id: "shared_ref_42",
          source_record_id: "payroll_batch_exclusion:shared_ref_42_a",
          obligation_kind: "excluded_hours_obligation",
          obligation_status: "routed_to_next_period",
          original_work_date: nil,
          target_pay_period: timely_corrective,
          destination_kind: "supplemental",
          action_due_on: Date.new(2026, 12, 22)
        )
        settled_same_ref = create_obligation!(
          snapshot: snapshot, record: rec4,
          raw_source_id: "shared_ref_42",
          source_record_id: "payroll_batch_exclusion:shared_ref_42_b",
          obligation_kind: "excluded_hours_obligation",
          obligation_status: "settled",
          original_work_date: nil
        )
        eval_nil_date_dup = described_class::ReadinessEvaluator.evaluate(company: company, native_effective_on: effective_on)
        expect(eval_nil_date_dup.blocked?).to be(true)
        nil_item = eval_nil_date_dup.items.find { |i| i[:item_key] == "routed_obligation:#{routed_nil_date.id}" }
        expect(nil_item[:paying_path_count]).to eq(2)
        expect(nil_item[:details]["failures"]).to include("multiple_paying_paths")

        settled_same_ref.update!(obligation_status: "superseded")
        expect(described_class::ReadinessEvaluator.evaluate(company: company, native_effective_on: effective_on).cleared?).to be(true)
      end
    end
  end

  describe "regression coverage for B2, SF1, SF3, SF4, SF5, SF7, SF8, SF9, SF10, and owner checksum" do
    it "B2: passes a single timely routed manual allocation (path_count == 1) and blocks when a duplicate legacy allocation exists (path_count == 2)" do
      non_demo = create(:company, organization: organization, demo: false, payroll_environment: "live")
      nd_emp = create(:employee, company: non_demo, first_name: "Ben", last_name: "Santos")
      source = TenantScope.with_company(non_demo.id) do
        TimeTrackingSource.new(
          company: non_demo, name: "AIRE Alloc Source", source_type: "aire_services",
          base_url: "https://time.example.com", shared_secret: "alloc-shared-secret", active: true,
          cutoff_enforcement_starts_on: Date.new(2026, 10, 1)
        ).tap { |s| s.save!(validate: false) }
      end
      nd_legacy = create(:pay_period, company: non_demo, start_date: Date.new(2026, 12, 1), end_date: Date.new(2026, 12, 15),
        pay_date: Date.new(2026, 12, 20), status: "draft")
      nd_timely_native = create(:pay_period, company: non_demo, start_date: effective_on, end_date: effective_on + 1.day,
        pay_date: Date.new(2026, 12, 20), cycle: "regular", run_purpose: "adjustment",
        run_purpose_source: "operator_selected", status: "draft")
      native_pi = create(:payroll_item, pay_period: nd_timely_native, employee: nd_emp, company: non_demo)
      legacy_pi = create(:payroll_item, pay_period: nd_legacy, employee: nd_emp, company: non_demo)

      TenantScope.with_company(non_demo.id) do
        routed_alloc = TimeTrackingManualAllocation.create!(
          company: non_demo, time_tracking_source: source, pay_period: nd_timely_native,
          payroll_item: native_pi, employee: nd_emp, created_by: admin,
          source_user_uuid: SecureRandom.uuid, source_time_entry_id: "entry_99", source_time_entry_version: 1,
          original_work_date: Date.new(2026, 12, 15), regular_hours: BigDecimal("4.00"), overtime_hours: BigDecimal("0.00"),
          reconciliation_note: "Routed across Dec 16 handoff within 7-day Guam deadline", status: "pending_commit"
        )

        # Single timely routed manual allocation MUST NOT match itself!
        eval_single = described_class::ReadinessEvaluator.evaluate(company: non_demo, native_effective_on: effective_on)
        expect(eval_single.cleared?).to be(true)
        alloc_item = eval_single.items.find { |i| i[:item_key] == "routed_manual_allocation:#{routed_alloc.id}" }
        expect(alloc_item).to include(status: "verified", blocking: false, paying_path_count: 1)

        # Adding a voided legacy duplicate does NOT false-block.
        TimeTrackingManualAllocation.create!(
          company: non_demo, time_tracking_source: source, pay_period: nd_legacy,
          payroll_item: legacy_pi, employee: nd_emp, created_by: admin,
          source_user_uuid: routed_alloc.source_user_uuid, source_time_entry_id: "entry_99", source_time_entry_version: 1,
          original_work_date: Date.new(2026, 12, 15), regular_hours: BigDecimal("4.00"), overtime_hours: BigDecimal("0.00"),
          reconciliation_note: "Voided legacy allocation", status: "voided"
        )
        expect(described_class::ReadinessEvaluator.evaluate(company: non_demo, native_effective_on: effective_on).cleared?).to be(true)

        # Adding a live non-voided legacy duplicate for the same entry MUST block with path_count == 2!
        nd_legacy_2 = create(:pay_period, company: non_demo, start_date: Date.new(2026, 11, 16), end_date: Date.new(2026, 11, 30),
          pay_date: Date.new(2026, 12, 5), status: "draft")
        legacy_pi_2 = create(:payroll_item, pay_period: nd_legacy_2, employee: nd_emp, company: non_demo)
        TimeTrackingManualAllocation.create!(
          company: non_demo, time_tracking_source: source, pay_period: nd_legacy_2,
          payroll_item: legacy_pi_2, employee: nd_emp, created_by: admin,
          source_user_uuid: routed_alloc.source_user_uuid, source_time_entry_id: "entry_99", source_time_entry_version: 2,
          original_work_date: Date.new(2026, 12, 15), regular_hours: BigDecimal("4.00"), overtime_hours: BigDecimal("0.00"),
          reconciliation_note: "Duplicate legacy allocation", status: "issued"
        )
        eval_dup = described_class::ReadinessEvaluator.evaluate(company: non_demo, native_effective_on: effective_on)
        expect(eval_dup.blocked?).to be(true)
        dup_item = eval_dup.items.find { |i| i[:item_key] == "routed_manual_allocation:#{routed_alloc.id}" }
        expect(dup_item).to include(status: "blocking", blocking: true, paying_path: "conflict_multiple_paths", paying_path_count: 2)
        expect(dup_item[:details]["failures"]).to include("multiple_paying_paths")
      end
    end

    it "SF7: blocks a calculated native-period run holding a previewed or applied external import" do
      non_demo = create(:company, organization: organization, demo: false, payroll_environment: "live")
      source = TenantScope.with_company(non_demo.id) do
        TimeTrackingSource.new(
          company: non_demo, name: "AIRE Calc Source", source_type: "aire_services",
          base_url: "https://time.example.com", shared_secret: "calc-shared-secret", active: true,
          cutoff_enforcement_starts_on: Date.new(2026, 10, 1)
        ).tap { |s| s.save!(validate: false) }
      end
      calc_native = create(:pay_period, company: non_demo, start_date: effective_on, end_date: Date.new(2026, 12, 31),
        pay_date: Date.new(2027, 1, 5), status: "calculated")

      TenantScope.with_company(non_demo.id) do
        imp = TimeTrackingImport.create!(
          company_id: non_demo.id,
          pay_period: calc_native,
          time_tracking_source: source,
          start_date: calc_native.start_date,
          end_date: calc_native.end_date,
          fetch_start_date: calc_native.start_date,
          fetch_end_date: calc_native.end_date,
          source_payload_hash: Digest::SHA256.hexdigest("calc-native-import"),
          status: "previewed"
        )

        eval_previewed = described_class::ReadinessEvaluator.evaluate(company: non_demo, native_effective_on: effective_on)
        expect(eval_previewed.blocked?).to be(true)
        expect(eval_previewed.blocking_codes).to include("precreated_draft")
        calc_item = eval_previewed.items.find { |i| i[:item_key] == "precreated_draft:#{calc_native.id}" }
        expect(calc_item).to include(blocking: true, disposition: "precreated_draft_has_external_import")
        expect(calc_item[:details]).to include("period_status" => "calculated", "external_import_ids" => [ imp.id ])

        imp.update!(status: "applied", applied_at: Time.current, applied_by: admin)
        eval_applied = described_class::ReadinessEvaluator.evaluate(company: non_demo, native_effective_on: effective_on)
        expect(eval_applied.blocked?).to be(true)
        expect(eval_applied.blocking_codes).to include("precreated_draft")
      end
    end

    it "SF8 (late corrections): blocks a late correction targeting a voided native period and never groups nil-seal corrections" do
      with_tenant do
        seal1 = PayrollSourceSeal.create!(
          company: company, pay_period: legacy_period, stage: "staff_approval",
          payable_revision_digest: "1" * 64, source_digest: "1" * 64,
          spanning_started_on: legacy_period.start_date, spanning_ended_on: legacy_period.end_date,
          material_ended_on: legacy_period.end_date, sealed_by: admin, sealed_at: Time.current
        )
        voided_native = create(
          :pay_period, company: company, start_date: effective_on, end_date: effective_on + 1.day,
          pay_date: Date.new(2026, 12, 20), cycle: "regular", run_purpose: "adjustment",
          run_purpose_source: "operator_selected", status: "draft", correction_status: "voided"
        )
        disp = PayrollLateCorrectionDisposition.create!(
          company: company, pay_period: legacy_period, payroll_source_seal: seal1,
          base_source_digest: "1" * 64, observed_source_digest: "2" * 64,
          paying_path: "corrective_paycheck", deliver_by: Date.new(2026, 12, 22),
          target_pay_period: voided_native, reason: "Late hours correction routed to voided period",
          approved_by: admin, approved_at: Time.current
        )

        eval_voided = described_class::ReadinessEvaluator.evaluate(company: company, native_effective_on: effective_on)
        expect(eval_voided.blocked?).to be(true)
        item = eval_voided.items.find { |i| i[:item_key] == "routed_late_correction:#{disp.id}" }
        expect(item).to include(blocking: true, paying_path: "none", paying_path_count: 0)
        expect(item[:details]["failures"]).to include("missing_or_invalid_target_period", "no_paying_path")

        # Verify nil payroll_source_seal_id does not group unrelated corrections together.
        timely_native = create(
          :pay_period, company: company, start_date: effective_on, end_date: effective_on + 1.day,
          pay_date: Date.new(2026, 12, 20), cycle: "regular", run_purpose: "adjustment",
          run_purpose_source: "operator_selected", status: "draft"
        )
        fake_a = instance_double(
          PayrollLateCorrectionDisposition,
          id: 9001, delivered?: false, pay_period: legacy_period, pay_period_id: legacy_period.id,
          effective_target_pay_period: timely_native, deliver_by: Date.new(2026, 12, 22),
          overdue?: false, approved_by_id: admin.id, observed_source_digest: "3" * 64,
          base_source_digest: "1" * 64, payroll_source_seal_id: nil, paying_path: "corrective_paycheck"
        )
        fake_b = instance_double(
          PayrollLateCorrectionDisposition,
          id: 9002, delivered?: false, pay_period: legacy_period, pay_period_id: legacy_period.id,
          effective_target_pay_period: timely_native, deliver_by: Date.new(2026, 12, 22),
          overdue?: false, approved_by_id: admin.id, observed_source_digest: "4" * 64,
          base_source_digest: "1" * 64, payroll_source_seal_id: nil, paying_path: "corrective_paycheck"
        )
        rel = instance_double(ActiveRecord::Relation)
        allow(PayrollLateCorrectionDisposition).to receive(:includes).and_return(rel)
        allow(rel).to receive(:where).and_return(rel)
        allow(rel).to receive(:order).and_return(rel)
        allow(rel).to receive(:to_a).and_return([ fake_a, fake_b ])
        allow(rel).to receive(:find_each).and_yield(fake_a).and_yield(fake_b)

        eval_nil_seals = described_class::ReadinessEvaluator.evaluate(company: company, native_effective_on: effective_on)
        item_a = eval_nil_seals.items.find { |i| i[:item_key] == "routed_late_correction:9001" }
        expect(item_a).to include(blocking: false, paying_path_count: 1)
      end
    end

    it "SF1 & SF9: ignores ancient committed periods outside lookback_days while blocking recent undelivered periods and verifying fence boundary" do
      with_tenant do
        ancient_period = create(
          :pay_period, company: company,
          start_date: Date.new(2026, 1, 1), end_date: Date.new(2026, 1, 15),
          pay_date: Date.new(2026, 1, 20), status: "committed",
          committed_at: guam.local(2026, 1, 16, 8, 0), committed_by_id: admin.id
        )
        create(
          :payroll_item, pay_period: ancient_period, employee: employee, company: company,
          payment_delivery_method: "paper_check", check_number: nil, check_printed_at: nil,
          net_pay: BigDecimal("800.00"), voided: false
        )

        # Ancient committed period (> 90 days before Dec 16) does NOT false-block or bloat pre_boundary_path!
        eval_default = described_class::ReadinessEvaluator.evaluate(company: company, native_effective_on: effective_on)
        expect(eval_default.cleared?).to be(true)
        expect(eval_default.summary).to include("lookback_days" => 90, "lookback_cutoff_on" => (effective_on - 90.days).iso8601)
        expect(eval_default.items.map { |i| i[:item_key] }).not_to include("pre_boundary_path:#{ancient_period.id}")

        recent_path_item = eval_default.items.find { |i| i[:item_key] == "pre_boundary_path:#{legacy_period.id}" }
        expect(recent_path_item[:details]).to include(
          "fence_external_write_allowed" => true,
          "native_period_fenced" => true,
          "native_period_refusal_code" => "period_owned_by_native_timekeeping",
          "reopens_native_periods" => false
        )

        # A recent undelivered check item (inside lookback window) DOES block!
        create(
          :payroll_item, pay_period: legacy_period, employee: employee, company: company,
          payment_delivery_method: "paper_check", check_number: nil, check_printed_at: nil,
          net_pay: BigDecimal("800.00"), voided: false
        )
        eval_recent_undelivered = described_class::ReadinessEvaluator.evaluate(company: company, native_effective_on: effective_on)
        expect(eval_recent_undelivered.blocked?).to be(true)
        expect(eval_recent_undelivered.blocking_codes).to include("undelivered_payment")
      end
    end

    it "SF4, SF5 & Nit: rejects dry_run/e2e clearance digests, preserves checksum parity with explained shadow diffs, and invalidates digest when owner changes" do
      with_tenant do
        # SF4: rehearsal_dry_run and rehearsal_e2e digests MUST be rejected for live activation!
        dry_run = runner.evaluate!(
          request_id: SecureRandom.uuid,
          native_effective_on: effective_on.iso8601,
          reason: "Dry run only",
          mode: "rehearsal_dry_run"
        )
        e2e = runner.run_end_to_end_rehearsal!(
          request_id: SecureRandom.uuid,
          native_effective_on: effective_on.iso8601,
          reason: "E2E drill only",
          include_rollback: true
        )
        [ dry_run.rehearsal.clearance_digest, e2e.rehearsal.clearance_digest ].each do |non_live_digest|
          expect do
            fence_transitions.begin_activation(
              request_id: SecureRandom.uuid,
              native_effective_on: effective_on.iso8601,
              expected_generation: 0,
              reason: "Attempt activation with non-readiness_check digest",
              clearance_digest: non_live_digest
            )
          end.to raise_error(Timekeeping::PeriodOwnershipFence::Error) { |e| expect(e.code).to eq("stale_handoff_clearance") }
        end

        # Nit: changing an item's owner invalidates an older clearance_digest!
        timely_corrective = create(
          :pay_period, company: company, start_date: effective_on, end_date: effective_on + 1.day,
          pay_date: Date.new(2026, 12, 20), cycle: "regular", run_purpose: "adjustment",
          run_purpose_source: "operator_selected", status: "draft"
        )
        snapshot, (record,) = create_verified_snapshot!(record_specs: [ { source_id: "owner_check", payload: { "id" => "owner_check" } } ])
        routed = create_obligation!(
          snapshot: snapshot, record: record,
          obligation_kind: "excluded_hours_obligation",
          obligation_status: "routed_to_next_period",
          target_pay_period: timely_corrective,
          destination_kind: "supplemental",
          action_due_on: Date.new(2026, 12, 22),
          evidence_summary: { "owner_user_id" => admin.id, "owner_label" => "Original Owner" }
        )

        # SF5: readiness_check with explained ad-hoc shadow_differences still matches persisted inventory_checksum!
        cleared_with_shadow = runner.evaluate!(
          request_id: SecureRandom.uuid,
          native_effective_on: effective_on.iso8601,
          reason: "Cleared readiness check with explained ad-hoc shadow diff",
          mode: "readiness_check",
          shadow_differences: [ {
            "item_key" => "adhoc_shadow_1", "hours_diff" => "0.50", "amount_cents_diff" => 1100,
            "explained" => true, "disposition" => "explained_rounding", "owner_label" => admin.name
          } ]
        )
        expect(cleared_with_shadow.rehearsal.outcome).to eq("cleared")

        # Mutate the obligation's owner -> older clearance_digest MUST be rejected as stale!
        routed.update!(evidence_summary: { "owner_user_id" => admin.id, "owner_label" => "Different Owner" })
        expect do
          fence_transitions.begin_activation(
            request_id: SecureRandom.uuid,
            native_effective_on: effective_on.iso8601,
            expected_generation: 0,
            reason: "Stale after owner change",
            clearance_digest: cleared_with_shadow.rehearsal.clearance_digest
          )
        end.to raise_error(Timekeeping::PeriodOwnershipFence::Error) { |e| expect(e.code).to eq("stale_handoff_clearance") }

        # Re-evaluate with explained shadow diff after owner change -> begin_activation SUCCEEDS!
        fresh_cleared = runner.evaluate!(
          request_id: SecureRandom.uuid,
          native_effective_on: effective_on.iso8601,
          reason: "Fresh readiness check with explained shadow diff",
          mode: "readiness_check",
          shadow_differences: [ {
            "item_key" => "adhoc_shadow_2", "hours_diff" => "0.50", "amount_cents_diff" => 1100,
            "explained" => true, "disposition" => "explained_rounding", "owner_label" => admin.name
          } ]
        )
        begun = fence_transitions.begin_activation(
          request_id: SecureRandom.uuid,
          native_effective_on: effective_on.iso8601,
          expected_generation: 0,
          reason: "Activate with fresh readiness_check clearance",
          clearance_digest: fresh_cleared.rehearsal.clearance_digest
        )
        expect(begun.fence.state).to eq("activating_native")

        # SF3: complete_activation failing with stale_handoff_clearance ALSO commits activation_refused event!
        routed.update!(evidence_summary: { "owner_user_id" => admin.id, "owner_label" => "Third Owner" })
        expect do
          fence_transitions.complete_activation(
            request_id: SecureRandom.uuid,
            expected_generation: begun.fence.activation_generation,
            external_fence_verification: nil,
            reason: "Complete activation with stale digest after owner mutation",
            clearance_digest: fresh_cleared.rehearsal.clearance_digest
          )
        end.to raise_error(Timekeeping::PeriodOwnershipFence::Error) { |e| expect(e.code).to eq("stale_handoff_clearance") }

        refusal_event = Timekeeping::PeriodOwnershipFence.fence_for(company).events.newest_first.first
        expect(refusal_event).to have_attributes(
          event_type: "activation_refused",
          outcome: "refused",
          refusal_code: "stale_handoff_clearance"
        )
      end
    end

    it "SF10: Phase A actually invokes PeriodOwnershipFence::Transitions even when a fence already exists in activating_native or native_active" do
      with_tenant do
        begun = fence_transitions.begin_activation(
          request_id: SecureRandom.uuid,
          native_effective_on: effective_on.iso8601,
          expected_generation: 0,
          reason: "Pre-existing activating_native fence"
        )

        # Spy to prove Transitions#complete_activation is genuinely invoked in Phase A!
        phase_a_calls = []
        allow_any_instance_of(Timekeeping::PeriodOwnershipFence::Transitions)
          .to receive(:complete_activation).and_wrap_original do |method, *args, **kwargs|
            phase_a_calls << :complete_activation
            method.call(*args, **kwargs)
          end

        result_activating = runner.run_end_to_end_rehearsal!(
          request_id: SecureRandom.uuid,
          native_effective_on: effective_on.iso8601,
          reason: "Rehearse while fence is activating_native"
        )
        expect(result_activating.drill_passed).to be(false)
        expect(result_activating.rehearsal.summary["drill_passed"]).to be(false)
        expect(phase_a_calls).to eq([ :complete_activation ])
        expect(result_activating.phases["phase_a_failing_checks"]).to include(
          "switch_stopped" => true,
          "switch_stopped_code" => "handoff_readiness_blocked",
          "transitions_step" => "complete_activation"
        )
        # Live fence was NOT mutated by the savepoint drill!
        expect(Timekeeping::PeriodOwnershipFence.fence_for(company).state).to eq("activating_native")
        expect(Timekeeping::PeriodOwnershipFence.fence_for(company).events.where(event_type: "activation_refused")).to be_empty

        # Now complete activation to native_active and prove Phase A rolls back + calls begin_activation inside savepoint!
        fence_transitions.complete_activation(
          request_id: SecureRandom.uuid,
          expected_generation: begun.fence.activation_generation,
          external_fence_verification: nil,
          reason: "Move fence to native_active"
        )
        begin_calls = []
        allow_any_instance_of(Timekeeping::PeriodOwnershipFence::Transitions)
          .to receive(:begin_activation).and_wrap_original do |method, *args, **kwargs|
            begin_calls << :begin_activation
            method.call(*args, **kwargs)
          end

        result_active = runner.run_end_to_end_rehearsal!(
          request_id: SecureRandom.uuid,
          native_effective_on: effective_on.iso8601,
          reason: "Rehearse while fence is native_active"
        )
        expect(result_active.drill_passed).to be(false)
        expect(result_active.phases.dig("phase_c_activation_and_fence_proof", "skipped")).to be(true)
        expect(begin_calls).to eq([ :begin_activation ])
        expect(result_active.phases["phase_a_failing_checks"]).to include(
          "switch_stopped" => true,
          "switch_stopped_code" => "handoff_readiness_blocked",
          "transitions_step" => "rollback_then_begin_activation"
        )
        expect(Timekeeping::PeriodOwnershipFence.fence_for(company).state).to eq("native_active")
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
    it "records and replays a failed drill when the switch stop was not proved despite a cleared inventory" do
      drill = runner
      allow(drill).to receive(:verify_phase_a_switch_stopped!).and_return(code: nil, step: "begin_activation")
      params = { request_id: SecureRandom.uuid, native_effective_on: effective_on.iso8601,
                 reason: "Missing switch stop proof", include_rollback: false }

      with_tenant do
        result = drill.run_end_to_end_rehearsal!(**params)
        expect(result.rehearsal.outcome).to eq("cleared")
        expect(result.phases.dig("phase_c_activation_and_fence_proof", "activated_state")).to eq("native_active")
        expect(result.drill_passed).to be(false)
        expect(result.rehearsal.summary.fetch("drill_passed")).to be(false)
        audit = AuditLog.find_by!(company_id: company.id, record_type: "TimekeepingHandoffRehearsal", record_id: result.rehearsal.id)
        expect(audit.metadata.fetch("drill_passed")).to be(false)

        replay = drill.run_end_to_end_rehearsal!(**params)
        expect(replay.replayed).to be(true)
        expect(replay.drill_passed).to be(false)
      end
    end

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

      expect(result.drill_passed).to be(true)
      expect(result.rehearsal.summary["drill_passed"]).to be(true)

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
