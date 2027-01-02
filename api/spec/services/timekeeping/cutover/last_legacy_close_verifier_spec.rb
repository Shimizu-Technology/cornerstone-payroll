# frozen_string_literal: true

require "rails_helper"
require "rake"

RSpec.describe Timekeeping::Cutover::LastLegacyCloseVerifier do
  include ActiveSupport::Testing::TimeHelpers
  include AirePayrollContractFixture
  include ExternalWorkforceHistoryHelpers
  include PeriodOwnershipFenceHelpers

  let(:company) { create(:company, client_payroll_approval_required: false) }
  let(:actor) { create(:user, company: company) }
  let(:employee) { create(:employee, :hourly, company: company, department: nil) }
  let(:source) { create(:time_tracking_source, company: company, source_type: "aire_services") }
  let(:boundary) { Date.new(2026, 10, 16) }
  let(:today) { Date.new(2026, 10, 21) }
  let(:period) do
    create(:pay_period, :committed, company: company, start_date: Date.new(2026, 10, 1), end_date: boundary - 1,
      pay_date: today, calculated_at: 3.hours.ago, approved_at: 2.hours.ago, approved_by_id: actor.id,
      committed_at: 1.hour.ago, committed_by_id: actor.id)
  end
  let(:item) do
    create(:payroll_item, :with_check, pay_period: period, employee: employee, hours_worked: 8,
      payment_delivery_method: "paper_check", net_pay: "950.17")
  end
  let(:raw) { build_aire_batch_payload }
  let(:batch) do
    checksum = raw.dig("export", "checksum")
    create(:time_tracking_import, pay_period: period, time_tracking_source: source, status: "applied",
      applied_at: 4.hours.ago, applied_by: actor, raw_payload: raw, processed_payload: raw.slice("schema_version", "batch_id").merge(
        "validation_version" => TimeTracking::BatchImportPreviewService::VALIDATION_VERSION, "batch_checksum" => checksum),
      external_batch_id: raw.fetch("batch_id"), external_batch_checksum: checksum, source_payload_hash: checksum,
      contract_version: "2.0", source_cutoff_at: Time.iso8601(raw.fetch("cutoff_at")))
  end
  let(:entry) { aire_time_entry(101, user_id: 42, work_date: "2026-10-05").merge("clock_in_at" => "2026-10-04T22:00:00Z") }
  let(:path) { { source_time_entry_id: "202", owner_system: "native_payroll", due_on: today, paying_path_count: 1 } }
  let(:seal) { PayrollSourceFreshness.new(period) }
  let(:deliver) { true }
  let(:clock_subject) { true }
  let(:approved_before_evidence_v4) { false }

  around do |example|
    travel_to(PayrollBusinessClock.zone.local(2026, 10, 21, 10)) do
      example.run
    end
  end

  before do
    source
    TimekeepingClockSubject.create!(company: company, employee: employee, subject_kind: "employee") if clock_subject
    TimeTracking::EntryAllocationRecorder.new(time_tracking_import: batch, payroll_item: item,
      source_employee: raw.fetch("employees").first).call
    if approved_before_evidence_v4
      evidence = seal.evidence.as_of(3)
      PayrollSourceSeal.create!(company: company, pay_period: period, stage: "staff_approval",
        sealed_by: actor, sealed_at: period.approved_at, source_digest: evidence.source_digest,
        payable_revision_digest: evidence.payable_revision_digest, native_manifest_digest: evidence.native_manifest_digest,
        source_watermark_at: evidence.source_watermark_at, spanning_started_on: evidence.spanning_started_on,
        spanning_ended_on: evidence.spanning_ended_on, material_ended_on: evidence.material_ended_on,
        evidence: { "version" => 3, "entries" => evidence.entries,
          "version_2_source_digest" => evidence.legacy.source_digest, "version_1_source_digest" => evidence.version_1_source_digest })
    else
      seal.seal!(stage: "staff_approval", actor: actor, at: period.approved_at)
    end
    seal.seal!(stage: "commit", actor: actor, at: period.committed_at)
    audit("approve", period.approved_at)
    audit("commit", period.committed_at)
    check_event("delivered") if deliver
    archive(entry)
    # With p3.16 deployed the fence is required: native_active from the boundary, bound to the source.
    force_fence!(company, actor, state: "native_active", effective_on: boundary, source: source)
  end

  def audit(action, at)
    create(:audit_log, company: company, user: actor, record_type: "pay_periods", record_id: period.id,
      action: "pay_periods##{action}", created_at: at)
  end

  def check_event(type, number = item.check_number)
    item.check_events.create!(event_type: type, user: actor, check_number: number, effective_on: today)
  end

  def archive(payload)
    record = bundle_record("time_entry", payload)
    contract = ExternalWorkforceHistory::Contract
    manifest = contract.canonical_json("record_counts" => { "time_entry" => 1 })
    snapshot = ExternalWorkforceSnapshot.create!(company: company, source_system: "aire", snapshot_key: SecureRandom.uuid,
      contract_version: 1, started_by_user: actor, last_attempt_at: Time.current, expected_record_count: 1,
      bundle_sha256: contract.bundle_sha256([ record.values_at("record_type", "source_id", "payload_sha256") ]),
      manifest_canonical: manifest, manifest_sha256: contract.sha256(manifest))
    bytes = contract.canonical_json(payload)
    snapshot.records.create!(company: company, source_system: "aire", record_type: "time_entry", source_id: "101",
      canonical_payload: bytes, payload_sha256: record.fetch("payload_sha256"), payload_bytesize: bytes.bytesize, chunk_index: 0)
    snapshot.update!(status: "completed", completed_at: Time.current)
    snapshot.update!(status: "verified", verified_by_user: actor, verified_at: Time.current)
  end

  def verify(**options)
    described_class.call(company: company, pay_period: period, native_effective_on: boundary,
      remaining_obligations: [ path ], **options)
  end

  it "reports actual delivery, frozen hashes and a canonical reproducible digest without personal data" do
    report = verify
    expect(report[:blockers]).to be_empty
    expect(report).to include(passed: true, delivered_net: "950.17", committed_net: "950.17", variance: "0.00",
      batch_sha256: batch.external_batch_checksum, obligation_count: 1)
    expect(report).to eq(verify)
    expect(report[:report_sha256]).to eq(Digest::SHA256.hexdigest(JSON.generate(report.except(:report_sha256))))
    [ raw["employees"].first["display_name"], employee.full_name, actor.email ].each do |value|
      expect(report.to_json).not_to include(value)
    end
  end

  context "when AIRE payroll was approved before evidence version 4 shipped" do
    let(:approved_before_evidence_v4) { true }

    it "passes the last legacy close after committing on the new release" do
      report = verify
      expect(report[:blockers]).to be_empty
      expect(report[:passed]).to be(true)
      staff, commit = PayrollSourceSeal.where(pay_period: period).order(:id).to_a
      expect(commit.evidence).to eq(staff.evidence)
      expect(commit.source_digest).to eq(staff.source_digest)
    end
  end

  it "executes only reads in company scope and queues no jobs" do
    sql = []
    capture = ->(event) { sql << event.payload[:sql].split.first.upcase }
    expect do
      ActiveSupport::Notifications.subscribed(capture, "sql.active_record") do
        expect(RlsSpecContext.strict { verify }[:passed]).to be(true)
      end
    end.not_to have_enqueued_job
    expect(sql & %w[DELETE INSERT UPDATE TRUNCATE]).to be_empty
  end

  it "rejects mismatched tenants and never exposes another company's totals" do
    report = verify(company: create(:company))
    expect(report[:blockers]).to eq([ "period_not_found" ])
    expect(report).not_to have_key(:committed_net)
  end

  it "requires a committed regular run with the clock boundary already active" do
    expect(verify(native_effective_on: today + 1)[:blockers]).to include("boundary_not_active")
    expect(verify(native_effective_on: period.end_date)[:blockers]).to include("post_boundary_time_claimed")
    period.update_columns(status: "approved", committed_at: nil)
    expect(verify[:blockers]).to include("legacy_period_not_committed")
  end

  it "rejects native claims even if the hours were subsequently removed" do
    demo = aire_demo_company
    user = create(:user, company: demo)
    run = create(:pay_period, :committed, company: demo)
    authorization = NativeTimePayAuthorization.create!(company: demo, starts_on: run.start_date,
      authorized_at: Time.current, authorized_by: user, reason: "Demo authorization")
    NativeTimePayApplication.create!(company: demo, pay_period: run, native_time_pay_authorization: authorization,
      employee_count: 0, day_count: 0, applied_by: user, applied_at: Time.current, idempotency_key: SecureRandom.uuid,
      request_fingerprint: "a" * 64, manifest_digest: "b" * 64, source_digest: "c" * 64, payable_revision_digest: "d" * 64)
    expect(verify(company: demo, pay_period: run)[:blockers]).to include("native_time_claimed_on_legacy_period")
  end

  it "reconciles an independent batch hash and checks Guam instants, including an exact midnight clock-out" do
    shift = { work_date: "2026-10-15", clock_in_at: "2026-10-15T13:00:00Z", clock_out_at: "2026-10-15T14:00:00Z" }
    evidence = { checksum: batch.external_batch_checksum, shifts: [ shift ] }
    expect(verify(external_batch_evidence: evidence)[:passed]).to be(true)
    shift[:clock_out_at] = "2026-10-15T14:00:01Z"
    expect(verify(external_batch_evidence: evidence)[:blockers]).to include("post_boundary_time_claimed")
    expect(verify(external_batch_evidence: { checksum: "a" * 64 })[:blockers]).to include("batch_integrity_mismatch")
  end

  it "detects an imported post-boundary line even when its saved allocation still predates the switch" do
    changed = raw.deep_dup
    changed["employees"].first["adjustments"].first["original_work_date"] = boundary.iso8601
    batch.update_columns(raw_payload: changed)
    expect(verify[:blockers]).to include("post_boundary_time_claimed", "batch_integrity_mismatch", "allocation_mismatch")
  end

  it "rejects changed hours even if the archived shift is still approved and pre-boundary" do
    archive(entry.merge("hours" => "8.01"))
    expect(verify[:blockers]).to include("history_entry_mismatch")
  end

  it "checks manual allocations independently of the frozen batch" do
    TimeTrackingManualAllocation.create!(company: company, time_tracking_source: source, pay_period: period,
      payroll_item: item, employee: employee, created_by: actor, source_time_entry_id: "303", source_time_entry_version: 2,
      source_user_uuid: SecureRandom.uuid, original_work_date: boundary, regular_hours: 1, overtime_hours: 0,
      reconciliation_note: "Manual allocation example")
    expect(verify[:blockers]).to include("post_boundary_time_claimed", "manual_allocation_unresolved")
  end

  it "does not pass a prior period when a later regular legacy period exists" do
    create(:pay_period, company: company, start_date: boundary, end_date: today - 1, pay_date: today)
    expect(verify(native_effective_on: today)[:blockers]).to include("not_last_legacy_period")
  end

  it "rejects an explicit untimely route, a zero path count and a missing due date" do
    bad = path.merge(timely_payment_path: false, paying_path_count: 0, due_on: "2026-02-30")
    expect(verify(remaining_obligations: [ bad ])[:blockers])
      .to include("untimely_payment_path", "missing_paying_path", "missing_payment_deadline")
  end

  it "rejects altered archive evidence and missing approvals" do
    archive(entry.merge("work_date" => boundary.iso8601, "approval_status" => "pending"))
    expect(verify[:blockers]).to include("history_entry_mismatch", "post_boundary_time_claimed")
    period.update_columns(approved_by_id: nil)
    expect(verify[:blockers]).to include("missing_approval")
  end

  it "detects a stale payable revision even after delivery and an unapproval after commit" do
    item.update_columns(net_pay: "950.18")
    audit("unapprove", Time.current)
    expect(verify[:blockers]).to include("stale_source_seal", "approval_audit_mismatch")
  end

  it "requires the approved client revision when retained" do
    period.update_columns(client_approval_retained: true)
    expect(verify[:blockers]).to include("missing_client_approval")
  end

  it "requires a recorded single timely path for every exclusion, including a period exclusion" do
    expect(verify(remaining_obligations: [])[:blockers]).to include("missing_owner", "missing_paying_path", "missing_payment_deadline")
    invalid = path.merge(owner_system: "invalid", paying_path_count: 2, due_on: today - 1)
    expect(verify(remaining_obligations: [ invalid ])[:blockers]).to include("missing_owner", "duplicate_paying_path", "missed_payment_deadline")
    expect(verify(remaining_obligations: [ path, path ])[:blockers]).to include("duplicate_paying_path")
    excluded = PayPeriodExcludedEmployee.create!(pay_period: period, employee: create(:employee, company: company))
    expect(verify[:blockers]).to include("missing_owner")
    other = path.except(:source_time_entry_id).merge(excluded_employee_id: excluded.id)
    expect(verify(remaining_obligations: [ path, other ])).to eq(verify(remaining_obligations: [ other, path ]))
    expect(verify(remaining_obligations: [ path, other ])[:passed]).to be(true)
  end

  it "checks the recorded deadline and owner on an open correction, regardless of a later supplied deadline" do
    commit = PayrollSourceSeal.find_by!(pay_period: period, stage: "commit")
    plan = PayrollLateCorrectionDisposition.create!(company: company, pay_period: period, payroll_source_seal: commit,
      base_source_digest: commit.source_digest, observed_source_digest: "a" * 64, paying_path: "next_regular_payroll",
      approved_by: actor, approved_at: Time.current, deliver_by: today, reason: "Approved late correction")
    expect(verify[:blockers]).to include("missing_owner")
    correction = path.except(:source_time_entry_id).merge(disposition_id: plan.id)
    expect(verify(remaining_obligations: [ path, correction ])[:passed]).to be(true)
    travel 1.day
    expect(verify(remaining_obligations: [ path.merge(due_on: today + 2), correction.merge(due_on: today + 2) ])[:blockers])
      .to include("missed_payment_deadline")
  end

  it "counts a cleared check once and rejects a replacement hold" do
    attrs = { pay_period: period, company: company, payroll_item: item, recorded_by: actor, check_number: item.check_number,
      amount: item.net_pay, effective_on: today }
    CheckReconciliationEvent.create!(**attrs, event_type: "cleared", evidence_type: "bank_statement",
      evidence_reference: "internal-proof", idempotency_key: SecureRandom.uuid)
    expect(verify).to include(passed: true, delivered_net: "950.17")
    %w[clearing_reversed replacement_required].each do |type|
      CheckReconciliationEvent.create!(**attrs, event_type: type, reason: "Verified replacement required", idempotency_key: SecureRandom.uuid)
    end
    expect(verify[:blockers]).to include("payment_not_delivered")
  end

  it "counts only the delivered replacement after a void" do
    original = item.check_number
    check_event("voided")
    item.update_columns(check_number: "9876", replaced_check_number: original)
    check_event("replaced")
    expect(verify).to include(passed: false, delivered_net: "0.00")
    check_event("delivered")
    expect(verify).to include(passed: true, delivered_net: "950.17")
  end

  it "rejects a second live instrument for one paycheck" do
    check_event("delivered", "9001")
    expect(verify[:blockers]).to include("duplicate_paying_path")
  end

  context "without delivery" do
    let(:deliver) { false }

    it "does not count prepared, printed or voided checks even with an owner" do
      pending = path.except(:source_time_entry_id).merge(payroll_item_id: item.id, owner_system: "legacy_last_payroll")
      item.update_columns(check_prepared_at: Time.current, check_prepared_source_updated_at: item.updated_at)
      expect(verify[:payments].first[:state]).to eq("prepared")
      item.update_columns(check_printed_at: Time.current)
      report = verify(remaining_obligations: [ path, pending ])
      expect(report[:payments].first[:state]).to eq("printed")
      expect(report).to include(passed: false, delivered_net: "0.00", variance: "950.17")
      expect(report[:blockers]).to contain_exactly("payment_not_delivered", "payment_variance")
      item.update_columns(voided: true)
      expect(verify[:payments].first[:state]).to eq("voided")
    end

    it "requires settlement and keeps the transfer reference out of the report" do
      item.update_columns(payment_delivery_method: "direct_deposit", check_number: nil)
      expect(verify[:blockers]).to include("missing_owner", "payment_not_delivered")
      DirectDepositPaymentConfirmation.create!(payroll_item: item, user: actor, settled_on: today, bank_reference: "private-proof")
      report = verify
      expect(report).to include(passed: true, delivered_net: "950.17")
      expect(report.to_json).not_to include("private-proof")
    end
  end

  context "with no native clock subjects at approval" do
    let(:clock_subject) { false }

    it "requires an intact approved review in lieu of absent seals, then detects a one-cent edit" do
      expect(verify[:blockers]).to include("missing_client_approval")
      snapshot = PayrollReview::CalculationSnapshot.new(pay_period: period).call
      PayrollReviewPackage.create!(company: company, pay_period: period, revision: 1, schema_version: "v1",
        calculation_checksum: snapshot[:checksum], calculation_snapshot: snapshot[:snapshot], source_manifest: snapshot[:source_manifest],
        generated_by: actor, generated_at: period.approved_at, published_at: period.approved_at,
        sent_for_client_approval_at: period.approved_at, status: "approved", approved_at: period.approved_at + 1.minute,
        approved_by: actor, approval_recorded_by: actor, approval_method: "client_portal",
        approval_acknowledgement: PayrollReviewPackage::APPROVAL_ACKNOWLEDGEMENT)
      expect(verify[:blockers]).to be_empty
      item.update_columns(net_pay: "950.16")
      expect(verify[:blockers]).to include("stale_review_revision")
    end
  end

  it "checks the linked target's delivery before closing a late plan" do
    target = create(:pay_period, :committed, company: company, start_date: boundary, end_date: boundary + 2,
      pay_date: today, committed_at: 5.minutes.ago)
    payment = create(:payroll_item, :with_check, pay_period: target, employee: employee, payment_delivery_method: "paper_check")
    commit = PayrollSourceSeal.find_by!(pay_period: period, stage: "commit")
    plan = PayrollLateCorrectionDisposition.create!(company: company, pay_period: period, payroll_source_seal: commit,
      base_source_digest: commit.source_digest, observed_source_digest: "a" * 64, paying_path: "next_regular_payroll",
      approved_by: actor, approved_at: 10.minutes.ago, deliver_by: today, reason: "Approved late correction",
      changes_summary: [ { "employee_id" => employee.id } ])
    PayrollLateCorrectionDelivery.create!(company: company, pay_period: period, linked_by: actor, linked_at: 8.minutes.ago,
      target_pay_period: target, payroll_late_correction_disposition: plan)
    expect(verify[:blockers]).to include("missing_owner")
    PayrollSourceFreshness.new(target).seal!(stage: "commit", actor: actor, at: target.committed_at)
    payment.check_events.create!(user: actor, event_type: "delivered", check_number: payment.check_number, effective_on: today)
    expect(verify[:blockers]).to be_empty
  end

  it "rejects malformed input without including it in the report" do
    report = verify(remaining_obligations: [ "private-value" ])
    expect(report[:blockers]).to eq([ "invalid_input" ])
    expect(report.to_json).not_to include("private-value")
  end

  it "blocks a company whose recorded fence is not native_active from the boundary" do
    expect(verify[:passed]).to be(true)
    TenantScope.with_company(company.id) do
      fence = TimekeepingPeriodOwnershipFence.find_by!(company_id: company.id)
      fence.update!(state: "rolling_back_to_legacy", activation_generation: 2, fence_nonce: SecureRandom.hex(16))
    end
    expect(verify[:blockers]).to include("ownership_fence_mismatch")
  end

  it "checks the optional ownership fence against the supplied activation date" do
    fence = Struct.new(:state, :native_effective_on, :time_tracking_source_id).new("native_active", boundary, source.id)
    tenant_id = company.id
    model = Class.new
    model.define_singleton_method(:find_by) { |company_id:| fence if company_id == tenant_id }
    stub_const("TimekeepingPeriodOwnershipFence", model)
    allow(Timekeeping::PeriodOwnershipFence).to receive(:fence_for).and_return(nil)
    expect(verify[:passed]).to be(true)
    fence.native_effective_on = boundary + 1
    expect(verify[:blockers]).to include("ownership_fence_mismatch")
  end

  it "prints a separate database target, returns the service JSON and exits nonzero on a blocked run" do
    Rake.with_application do
      load Rails.root.join("lib/tasks/timekeeping_cutover_last_legacy.rake")
      task = Rake::Task["timekeeping_cutover:verify_last_legacy_close"]
      allow(ENV).to receive(:fetch).and_call_original
      allow(ENV).to receive(:fetch).with("COMPANY_ID").and_return(company.id.to_s)
      allow(ENV).to receive(:fetch).with("PAY_PERIOD_ID").and_return(period.id.to_s)
      allow(ENV).to receive(:fetch).with("NATIVE_EFFECTIVE_ON").and_return(boundary.iso8601)
      allow(ENV).to receive(:fetch).with("REMAINING_OBLIGATIONS_JSON", "[]").and_return([ path ].to_json)
      expected = JSON.generate(verify)
      expect { task.execute }.to output("#{expected}\n").to_stdout.and output(/#{ApplicationRecord.connection_db_config.database}/).to_stderr
      allow(ENV).to receive(:fetch).with("REMAINING_OBLIGATIONS_JSON", "[]").and_return("[]")
      expect { task.execute }.to raise_error(SystemExit) { |error| expect(error.status).to eq(1) }
        .and output(/"passed":false/).to_stdout.and output(/\S/).to_stderr
    end
  end
end
