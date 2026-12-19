# frozen_string_literal: true

require "rails_helper"
require "timeout"

# Verifies canonical lock ordering in PayrollFilingEvidenceRecorder:
#   Organization -> Company -> CompanyModuleSwitch
#   -> W2cCorrectionBatch (id ASC, FOR NO KEY UPDATE)
#   -> PayrollFilingRecord (id ASC, FOR NO KEY UPDATE)
#   -> advisory(company: payroll_filing_evidence)
#   -> ClientDocument (id ASC)
#
# Because W2cCorrectionBatch is locked BEFORE PayrollFilingRecord, a concurrent
# transaction holding Company (FOR KEY SHARE) -> W2cCorrectionBatch can safely
# acquire PayrollFilingRecord without an AB/BA deadlock, and concurrent batch
# writes (e.g. void! vs filing submission) serialize deterministically.
RSpec.describe "W-2c filing evidence canonical lock order concurrency", :postgres_concurrency do
  self.use_transactional_tests = false

  let(:pool) { ActiveRecord::Base.connection_pool }

  before do
    @token = SecureRandom.hex(4)
    @workers = []
    @organization = create(:organization, slug: "w2c-lock-#{@token}", client_limit: 5)
    @company = create(:company, organization: @organization, name: "W2c Lock Co #{@token}")
    @actor = create(:user, organization: @organization, company: @company, role: :org_admin, email: "w2c-lock-#{@token}@example.test")
    @employee = create(:employee, company: @company, department: nil, first_name: "Ana", last_name: "Reyes", ssn_encrypted: "123-45-6789")
    ModuleSwitch.turn_on!(@company, W2cCorrectionBatch::SWITCH_KEY, actor: @actor, expected_id: nil)

    @ssa_orig = w2c_original_record(@company, agency: "ssa", tax_year: 2026, status: "accepted")
    @drt_orig = w2c_original_record(@company, agency: "drt", tax_year: 2026, status: "accepted")
  end

  after do
    @workers&.each do |thread|
      Timeout.timeout(10) { thread.join }
    rescue StandardError
      raise if thread.alive?
    end

    if @company
      ApplicationRecord.transaction do
        ApplicationRecord.connection.execute("SET LOCAL session_replication_role = replica")
        W2cCorrectionItem.where(company_id: @company.id).delete_all
        W2cCorrectionBatch.where(company_id: @company.id).delete_all
        PayrollFilingEvent.where(company_id: @company.id).delete_all
        PayrollFilingRecord.where(company_id: @company.id).delete_all
        ClientDocument.where(company_id: @company.id).delete_all
        with_audit_log_owner_escape_hatch { AuditLog.where(company_id: @company.id).delete_all }
        with_audit_log_owner_escape_hatch { AuditLog.where(organization_id: @organization.id).delete_all }
        CompanyModuleSwitch.where(company_id: @company.id).delete_all
        Employee.where(company_id: @company.id).delete_all
        Department.where(company_id: @company.id).delete_all
        User.where(id: @actor.id).delete_all
        Organization.where(id: @organization.id).update_all(primary_company_id: nil)
        FinanceBook.where(organization_id: @organization.id).delete_all
        Company.where(id: @company.id).delete_all
        Organization.where(id: @organization.id).delete_all
      end
    end
  end

  def create_evidence_doc(suffix)
    create(
      :client_document,
      company: @company,
      uploaded_by: @actor,
      category: "filing_evidence",
      visible_to_client: false,
      scan_status: "clean",
      file_key: "client_documents/test/w2c_lock_#{@token}_#{suffix}.pdf"
    )
  end

  def create_ready_batch(agencies: %w[ssa drt], channel: "bso_direct_entry")
    service = W2c::BatchService.new(actor: @actor)
    batch = service.create!(
      company: @company,
      attributes: {
        tax_year: 2026,
        target_agencies: agencies,
        reason_summary: "Lock order test",
        ssa_submission_channel: agencies.include?("ssa") ? channel : nil,
        ssa_original_filing_record_id: agencies.include?("ssa") ? @ssa_orig.id : nil,
        drt_original_filing_record_id: agencies.include?("drt") ? @drt_orig.id : nil
      }.compact
    )
    service.upsert_item!(
      batch: batch,
      attributes: {
        lock_version: batch.lock_version,
        employee_id: @employee.id,
        before_ssn: "123456789",
        before_values: w2c_values(social_security_wages: "50000.00"),
        after_values: w2c_values(social_security_wages: "51500.00")
      }
    )
    batch.reload
    if agencies.sort == %w[drt ssa]
      batch = service.attest_shared_baseline!(
        batch: batch,
        attributes: {
          lock_version: batch.lock_version,
          ssa_baseline_verified: true,
          drt_baseline_verified: true,
          verified_on: "2026-02-01",
          reference_or_note: "Checked both originals"
        }
      )
    end
    batch = service.verify_baseline!(batch: batch, lock_version: batch.lock_version)
    batch = service.review!(batch: batch, lock_version: batch.lock_version)
    if agencies.include?("ssa")
      batch = service.confirm_ssa_complete!(
        batch: batch,
        attributes: { lock_version: batch.lock_version, verified_on: "2026-02-05", reference_or_note: "BSO" }
      )
    end
    service.mark_ready!(batch: batch, lock_version: batch.lock_version)
  end

  def worker
    thread = Thread.new do
      pool.with_connection { yield }
    end
    @workers << thread
    thread
  end

  def pg_pid
    ActiveRecord::Base.connection.select_value("SELECT pg_backend_pid()").to_i
  end

  def pop(queue)
    Timeout.timeout(10) { queue.pop }
  end

  def wait_for_blocked_pid(pid)
    Timeout.timeout(10) do
      loop do
        row = pool.with_connection do |conn|
          conn.select_one("SELECT wait_event_type FROM pg_stat_activity WHERE pid = #{pid.to_i}")
        end
        return if row && row["wait_event_type"] == "Lock"

        sleep 0.02
      end
    end
  end

  it "acquires W2cCorrectionBatch before PayrollFilingRecord during W-2c amendment submission without deadlocking" do
    batch = create_ready_batch(agencies: %w[ssa], channel: "bso_direct_entry")
    evidence_doc = create_evidence_doc("ssa-sub")

    holding_batch = Queue.new
    recorder_pid = Queue.new
    acquire_filing_and_release = Queue.new

    holder = worker do
      ApplicationRecord.transaction do
        # Compatible with PayrollFilingEvidenceRecorder's FOR NO KEY UPDATE on Company
        Company.where(id: @company.id).lock("FOR KEY SHARE").load
        W2cCorrectionBatch.where(id: batch.id).lock("FOR NO KEY UPDATE").load
        holding_batch << true
        pop(acquire_filing_and_release)
        # If the recorder had locked PayrollFilingRecord before W2cCorrectionBatch,
        # this would deadlock immediately.
        PayrollFilingRecord.where(id: @ssa_orig.id).lock("FOR NO KEY UPDATE").load
      end
      :holder_ok
    end
    pop(holding_batch)

    recorder_thread = worker do
      recorder_pid << pg_pid
      PayrollFilingEvidenceRecorder.new(
        company: Company.find(@company.id),
        actor: User.find(@actor.id),
        evidence_document: ClientDocument.find(evidence_doc.id),
        attributes: {
          filing_type: "w2_gu_w3_ss",
          tax_year: 2026,
          agency: "ssa",
          filing_kind: "amendment",
          event_type: "submitted",
          expected_head_id: @ssa_orig.id,
          expected_effective_baseline_id: @ssa_orig.id,
          correction_record_type: "W2cCorrectionBatch",
          correction_record_id: batch.id,
          reference_number: "BSO-LOCK-1",
          preparer_name: "Payroll Admin",
          occurred_at: "2026-03-10T12:00:00Z",
          notes: "Lock-order submission proof",
          idempotency_key: SecureRandom.uuid
        }
      ).call
      :recorder_ok
    end

    wait_for_blocked_pid(pop(recorder_pid))
    acquire_filing_and_release << true

    expect(Timeout.timeout(15) { holder.value }).to eq(:holder_ok)
    expect(Timeout.timeout(15) { recorder_thread.value }).to eq(:recorder_ok)
    expect(batch.reload.status).to eq("filed")
    expect(batch.ssa_filing_record_id).to be_present
  end

  it "acquires W2cCorrectionBatch before PayrollFilingRecord during DRT outcome sync without deadlocking" do
    batch = create_ready_batch(agencies: %w[drt])
    submit_doc = create_evidence_doc("drt-sub")
    ack_doc = create_evidence_doc("drt-ack")

    submit_event = PayrollFilingEvidenceRecorder.new(
      company: @company,
      actor: @actor,
      evidence_document: submit_doc,
      attributes: {
        filing_type: "w2_gu_w3_ss",
        tax_year: 2026,
        agency: "drt",
        filing_kind: "amendment",
        event_type: "submitted",
        expected_head_id: @drt_orig.id,
        expected_effective_baseline_id: @drt_orig.id,
        correction_record_type: "W2cCorrectionBatch",
        correction_record_id: batch.id,
        reference_number: "DRT-LOCK-1",
        preparer_name: "Payroll Admin",
        occurred_at: "2026-03-10T12:00:00Z",
        notes: "DRT W-2cGU submitted",
        idempotency_key: SecureRandom.uuid
      }
    ).call
    drt_amendment_id = submit_event.payroll_filing_record_id

    holding_batch = Queue.new
    recorder_pid = Queue.new
    acquire_filing_and_release = Queue.new

    holder = worker do
      ApplicationRecord.transaction do
        Company.where(id: @company.id).lock("FOR KEY SHARE").load
        W2cCorrectionBatch.where(id: batch.id).lock("FOR NO KEY UPDATE").load
        holding_batch << true
        pop(acquire_filing_and_release)
        PayrollFilingRecord.where(id: drt_amendment_id).lock("FOR NO KEY UPDATE").load
      end
      :holder_ok
    end
    pop(holding_batch)

    outcome_thread = worker do
      recorder_pid << pg_pid
      PayrollFilingEvidenceRecorder.new(
        company: Company.find(@company.id),
        actor: User.find(@actor.id),
        evidence_document: ClientDocument.find(ack_doc.id),
        attributes: {
          filing_type: "w2_gu_w3_ss",
          tax_year: 2026,
          agency: "drt",
          filing_kind: "amendment",
          filing_record_id: drt_amendment_id,
          event_type: "accepted",
          reference_number: "DRT-ACK-LOCK-1",
          preparer_name: "Payroll Admin",
          occurred_at: "2026-03-12T12:00:00Z",
          notes: "DRT accepted",
          idempotency_key: SecureRandom.uuid
        }
      ).call
      :outcome_ok
    end

    wait_for_blocked_pid(pop(recorder_pid))
    acquire_filing_and_release << true

    expect(Timeout.timeout(15) { holder.value }).to eq(:holder_ok)
    expect(Timeout.timeout(15) { outcome_thread.value }).to eq(:outcome_ok)
    expect(batch.reload.drt_sibling_tracking["status"]).to eq("accepted")
  end

  it "deterministically serializes concurrent W2c::BatchService#void! and PayrollFilingEvidenceRecorder submission with zero deadlocks" do
    batch = create_ready_batch(agencies: %w[ssa], channel: "bso_direct_entry")
    evidence_doc = create_evidence_doc("race-sub")

    ready = Queue.new
    go = Queue.new

    void_thread = worker do
      ready << true
      pop(go)
      W2c::BatchService.new(actor: User.find(@actor.id)).void!(
        batch: W2cCorrectionBatch.find(batch.id),
        lock_version: batch.lock_version,
        reason: "Voiding before submission"
      )
      :voided
    rescue W2c::BatchService::Error, ActiveRecord::StaleObjectError => e
      [ :void_refused, e.class.name ]
    end

    submit_thread = worker do
      ready << true
      pop(go)
      PayrollFilingEvidenceRecorder.new(
        company: Company.find(@company.id),
        actor: User.find(@actor.id),
        evidence_document: ClientDocument.find(evidence_doc.id),
        attributes: {
          filing_type: "w2_gu_w3_ss",
          tax_year: 2026,
          agency: "ssa",
          filing_kind: "amendment",
          event_type: "submitted",
          expected_head_id: @ssa_orig.id,
          expected_effective_baseline_id: @ssa_orig.id,
          correction_record_type: "W2cCorrectionBatch",
          correction_record_id: batch.id,
          reference_number: "BSO-RACE-1",
          preparer_name: "Payroll Admin",
          occurred_at: "2026-03-10T12:00:00Z",
          notes: "Concurrent submission",
          idempotency_key: SecureRandom.uuid
        }
      ).call
      :filed
    rescue PayrollFilingEvidenceRecorder::Error => e
      [ :submit_refused, e.class.name ]
    end

    2.times { pop(ready) }
    2.times { go << true }

    void_outcome = Timeout.timeout(15) { void_thread.value }
    submit_outcome = Timeout.timeout(15) { submit_thread.value }

    batch.reload
    if void_outcome == :voided
      expect(submit_outcome.first).to eq(:submit_refused)
      expect(batch.status).to eq("voided")
      expect(batch.ssa_filing_record_id).to be_nil
    else
      expect(submit_outcome).to eq(:filed)
      expect(void_outcome.first).to eq(:void_refused)
      expect(batch.status).to eq("filed")
      expect(batch.ssa_filing_record_id).to be_present
    end
  end
end
