# frozen_string_literal: true

require "rails_helper"
require "rake"

RSpec.describe Timekeeping::Retirement::LegacyConnectionsVerifier do
  include ActiveJob::TestHelper

  let(:company) { create(:company) }
  let(:actor) { create(:user, company: company) }
  let(:source) { create(:time_tracking_source, company: company, source_type: "aire_services", active: false) }
  let(:calendar) { create(:aire_payroll_calendar_period, company: company, time_tracking_source: source) }
  let(:verifier) { described_class.new(company: company) }
  let(:archive) do
    contract = ExternalWorkforceHistory::Contract
    bytes = contract.canonical_json("description" => "Confidential archived time", "id" => 101)
    manifest = contract.canonical_json("record_counts" => { "time_entry" => 1 })
    snapshot = ExternalWorkforceSnapshot.create!(company: company, source_system: "aire", snapshot_key: SecureRandom.uuid,
      contract_version: 1, started_by_user: actor, last_attempt_at: Time.current, expected_record_count: 1,
      bundle_sha256: contract.bundle_sha256([ [ "time_entry", "101", contract.sha256(bytes) ] ]),
      manifest_canonical: manifest, manifest_sha256: contract.sha256(manifest))
    snapshot.records.create!(company: company, source_system: "aire", record_type: "time_entry", source_id: "101",
      canonical_payload: bytes, payload_sha256: contract.sha256(bytes), payload_bytesize: bytes.bytesize, chunk_index: 0)
    snapshot.update!(status: "completed", completed_at: Time.current)
    snapshot.update!(status: "verified", verified_by_user: actor, verified_at: Time.current)
    snapshot
  end

  def fixtures
    create(:aire_payroll_calendar_publication, aire_payroll_calendar_period: calendar, delivery_status: "delivered")
    create(:payroll_item, pay_period: calendar.pay_period, employee: create(:employee, company: company))
    archive
  end

  def check(report, key)
    report.fetch("checks").find { |row| row.fetch("key") == key }
  end

  it "runs both dispatchers and all nine AIRE jobs twice in isolation and emits reproducible anonymous evidence" do
    fixtures
    expect(TimeTracking::Client).not_to receive(:new)
    before = [ AuditLog, AirePayrollEvent, TimeTrackingImport, AirePayrollCalendarPublication, TimeTrackingManualAllocation ].index_with(&:count)
    report = verifier.verify
    expect(report).to include("passed" => true, "incomplete" => false)
    expect(report["checks"].pluck("key")).to eq(described_class::CHECKS)
    expect(check(report, "scheduled_jobs_detached_safety").dig("detail", "jobs_exercised").size).to eq(9)
    expect(check(report, "rollback_isolation")["detail"]).to include("clean" => true, "connector_rows_unchanged" => true,
      "outbound" => { "http" => 0, "jobs" => 0, "mail" => 0, "transport" => 0 })
    expect(before.keys.index_with(&:count)).to eq(before)
    expect(enqueued_jobs).to be_empty
    expect(report["digest_sha256"]).to eq(described_class.digest(report))
    expect(verifier.verify).to eq(report)
    [ company.name, actor.name, source.name, source.shared_secret, archive.snapshot_key, "Confidential", calendar.external_pay_period_id ].each do |value|
      expect(JSON.generate(report)).not_to include(value)
    end
  end

  it "refuses production and production builds labelled staging without entering isolation" do
    allow(Rails.env).to receive(:production?).and_return(true)
    allow(ENV).to receive(:[]).and_call_original
    expect(described_class::Isolation).not_to receive(:run)
    %w[production staging local rehearsal].each do |deployment|
      allow(ENV).to receive(:[]).with("DEPLOYMENT_ENV").and_return(deployment)
      expect(verifier.verify).to include("incomplete" => true, "passed" => false)
    end
  end

  it "cannot turn missing source, archive, probe data or paused processing into positive evidence" do
    expect(verifier.verify).to include("incomplete" => true, "passed" => false)
    source
    expect(check(verifier.verify, "historical_operations_without_legacy_service")["status"]).to eq("not_run")
    archive
    expect(check(verifier.verify, "scheduled_jobs_detached_safety")["status"]).to eq("not_run")
    allow(ConnectedPayrollMode).to receive(:enabled?).and_return(false)
    expect(check(verifier.verify, "scheduled_jobs_detached_safety").dig("detail", "reason")).to eq("connected_payroll_paused")
  end

  it "never detaches or invokes a job on an active source" do
    source.update!(active: true)
    expect(described_class::Isolation).not_to receive(:run)
    expect(verifier.verify).to include("incomplete" => true, "passed" => false)
    expect(source.reload).to be_active
  end

  it "fails the drain for every outstanding obligation even if reserved or failed, scoped to the whole company" do
    fixtures
    item = PayrollItem.find_by!(company: company)
    period = item.pay_period
    other_source = create(:time_tracking_source, company: company, active: false)
    batch = create(:time_tracking_import, :finalized_aire_batch, time_tracking_source: other_source, pay_period: period)
    ack = AirePayrollAcknowledgement.record!(time_tracking_import: batch, status: "imported", occurred_at: Time.current)
    ack.update!(enqueued_at: Time.current)
    AirePayrollEntryAcknowledgement.create!(time_tracking_import: batch, payroll_item: item, source_event_key: "private",
      event_id: "private", source_user_id: "private", source_time_entry_id: "private", status: "committed", occurred_at: Time.current)
    publication = create(:aire_payroll_calendar_publication, aire_payroll_calendar_period: calendar, schedule_version: 2,
      delivery_status: "failed", next_delivery_attempt_at: 1.day.from_now)
    AirePayrollEvent.create!(aire_payroll_calendar_period: calendar, aire_payroll_calendar_publication: publication,
      time_tracking_source: source, event_id: SecureRandom.uuid, event_type: AirePayrollEvent::EVENT_TYPE,
      occurred_at: Time.current, payload: {}, payload_checksum: "a" * 64, payroll_batch_id: SecureRandom.uuid,
      payroll_batch_checksum: "b" * 64, verification_status: "failed")
    TimeTrackingLateHoursRun.create!(company: company, time_tracking_source: source, origin_pay_period: period,
      adjustment_pay_period: create(:pay_period, company: company), created_by: actor, command_id: SecureRandom.uuid, state: "ambiguous")
    allocation = TimeTrackingManualAllocation.create!(company: company, time_tracking_source: source, pay_period: period,
      payroll_item: item, employee: item.employee, created_by: actor, source_user_uuid: SecureRandom.uuid,
      source_time_entry_id: "private", source_time_entry_version: 1, original_work_date: period.start_date,
      regular_hours: 1, overtime_hours: 0, reconciliation_note: "private", status: "issued",
      payment_cancellation_intent: { "command_id" => SecureRandom.uuid })
    operation = AireHistoryOperation.create!(company: company, time_tracking_source: source, actor: actor,
      kind: "approve", request_key: SecureRandom.uuid, arguments: { "private" => "private" })
    create(:aire_payroll_calendar_publication)
    before = [ ack, allocation, operation ].map { |record| record.reload.attributes }
    report = verifier.verify
    expect(report).to include("passed" => false, "incomplete" => false)
    expect(check(report, "pending_work_and_acknowledgements")).to include("status" => "fail", "detail" => {
      "batch_acknowledgements" => 1, "entry_acknowledgements" => 1, "correction_receipts" => 0,
      "calendar_publications" => 1, "events" => 1, "late_hours_runs" => 1, "manual_allocations" => 1, "history_operations" => 1
    })
    expect(check(report, "rollback_isolation")["status"]).to eq("pass")
    expect(JSON.generate(report)).not_to include("private")
    2.times do
      AireManualAllocationSyncJob.perform_now(allocation.id)
      AireHistoryOperationJob.perform_now(operation.id)
    end
    expect([ ack, allocation, operation ].map { |record| record.reload.attributes }).to eq(before)
    expect(AuditLog.where(action: Timekeeping::Retirement::LegacyConnectionPolicy::JOB_ACTION).count).to eq(2)
  end

  it "counts blocked HTTP, enqueue and mail attempts even when code swallows the errors" do
    fixtures
    allow(AirePayrollCalendarDispatchJob).to receive(:perform_now).and_wrap_original do |method|
      [
        -> { Net::HTTP.start("example.invalid") },
        -> { AirePayrollStatusSyncJob.perform_later(-1) },
        -> { Mail.new.deliver! }
      ].each do |attempt|
        expect(&attempt).to raise_error(described_class::Isolation::OutboundAttempt)
      end
      method.call
    end
    report = verifier.verify
    expect(report["passed"]).to be(false)
    expect(check(report, "scheduled_jobs_detached_safety")["status"]).to eq("fail")
    expect(check(report, "rollback_isolation")["detail"]).to include("clean" => false,
      "outbound" => { "http" => 2, "jobs" => 2, "mail" => 2, "transport" => 0 })
    expect(described_class::Isolation.active?).to be(false)
    expect(enqueued_jobs).to be_empty
  end

  it "fails closed when the archive does not verify or a queued job raises, without exposing exception text" do
    fixtures
    allow_any_instance_of(ExternalWorkforceHistory::SnapshotVerifier).to receive(:check).and_return(
      verified: false, record_total: 1, record_failures: [ "confidential error" ])
    allow(AirePayrollCalendarSourceRefreshJob).to receive(:perform_now).and_raise("confidential error")
    report = verifier.verify
    expect(report["passed"]).to be(false)
    expect(check(report, "scheduled_jobs_detached_safety")["status"]).to eq("fail")
    expect(check(report, "historical_operations_without_legacy_service")["status"]).to eq("fail")
    expect(check(report, "rollback_isolation")["status"]).to eq("pass")
    expect(JSON.generate(report)).not_to include("confidential")
  end

  it "fails a late replay which refuses but leaves no recorded disposition" do
    fixtures
    allow(Timekeeping::Retirement::LegacyConnectionPolicy).to receive(:refuse_inbound)
    report = verifier.verify
    expect(check(report, "late_inbound_and_queued_message_disposition")["status"]).to eq("fail")
    expect(report["passed"]).to be(false)
  end

  it "prints canonical JSON, exits unsuccessfully for missing evidence and succeeds on a detached copy" do
    task_name = "timekeeping_retirement:verify_legacy_connections"
    Rails.application.load_tasks unless Rake::Task.task_defined?(task_name)
    task = Rake::Task[task_name]
    task.reenable
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("COMPANY_ID").and_return(company.id.to_s)
    expected = JSON.generate(verifier.verify)
    expect do
      expect { task.invoke }.to raise_error(SystemExit) { |error| expect(error.status).to eq(1) }
    end.to output("#{expected}\n").to_stdout.and output(/incomplete/).to_stderr
    task.reenable
    fixtures
    expected = JSON.generate(verifier.verify)
    expect { task.invoke }.to output("#{expected}\n").to_stdout.and output(/DB target/).to_stderr
  ensure
    task&.reenable
  end
end
