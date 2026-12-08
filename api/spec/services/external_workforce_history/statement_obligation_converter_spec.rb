# frozen_string_literal: true

require "rails_helper"

RSpec.describe ExternalWorkforceHistory::StatementObligationConverter do
  include ExternalWorkforceHistoryHelpers

  let(:organization) { create(:organization) }
  let(:company) { aire_demo_company(organization: organization) }
  let(:admin) { create(:user, role: :org_admin, organization: organization, company: company) }
  let!(:ana) { create(:employee, company: company, first_name: "Ana", last_name: "Cruz", email: "ana@harborfinch.test") }
  let!(:pay_period) do
    create(:pay_period, company: company, start_date: Date.new(2026, 11, 1), end_date: Date.new(2026, 11, 15),
      pay_date: Date.new(2026, 11, 20), status: "draft")
  end
  let!(:next_pay_period) do
    create(:pay_period, company: company, start_date: Date.new(2026, 11, 16), end_date: Date.new(2026, 11, 30),
      pay_date: Date.new(2026, 12, 5), status: "draft")
  end
  let(:ana_uuid) { SecureRandom.uuid }
  let(:bundle_dir) { Dir.mktmpdir("ewh-p314-svc") }
  let(:converter) { described_class.new }
  let(:evidence) { ExternalWorkforceHistory::StatementObligationEvidence.new }

  before { enable_phone_clock_for!(company, admin) }
  after { FileUtils.remove_entry(bundle_dir) }

  def import_snapshot!(records, snapshot_key: "aire-p314-#{SecureRandom.hex(3)}", dir: bundle_dir)
    write_bundle(dir, records: records, snapshot_key: snapshot_key, chunk_size: 10)
    TenantScope.with_company(company.id) do
      ExternalWorkforceHistory::SnapshotImporter.new.import!(
        company: company,
        reader: ExternalWorkforceHistory::BundleReader.new(dir),
        authorize: ->(_locked) { admin }
      ).fetch(:snapshot_id)
    end
  end

  def map_worker!(source_worker_id, employee)
    TenantScope.with_company(company.id) do
      mapping = ExternalWorkforceIdentityMapping.find_by!(company_id: company.id, source_worker_id: source_worker_id.to_s)
      ExternalWorkforceHistory::IdentityMapper.new.record_disposition!(
        company: company,
        mapping_id: mapping.id,
        disposition: "matched",
        employee_id: employee.id,
        reason: "Verified match for p3.14 test",
        lock_version: mapping.lock_version,
        authorize: ->(_locked) { admin }
      )
    end
  end

  it "converts original statements, batches, receipts, exclusions, late corrections, and open obligations idempotently without payment authority" do
    batch_payload = aire_payroll_batch(101, public_id: "batch_nov_1", start_date: "2026-11-01", end_date: "2026-11-15")
    records = [
      bundle_record("worker", aire_worker(11, first_name: "Ana", last_name: "Cruz", email: "ana@harborfinch.test", uuid: ana_uuid)),
      bundle_record("payroll_calendar_period", aire_calendar_period(1, external_pay_period_id: pay_period.id, payroll_batch_id: 101)),
      bundle_record("payroll_batch", batch_payload),
      bundle_record("payroll_batch_entry", aire_payroll_batch_entry(201, payroll_batch_id: 101, source_user_id: 11, source_user_uuid: ana_uuid, source_kind: "current")),
      bundle_record("payroll_batch_entry", aire_payroll_batch_entry(202, payroll_batch_id: 101, source_user_id: 11, source_user_uuid: ana_uuid, source_time_entry_id: 505, source_kind: "carryover", total_hours: "2.00", regular_hours: "2.00")),
      bundle_record("payroll_batch_processing_event", aire_batch_processing_event(301, payroll_batch_id: 101, external_pay_period_id: pay_period.id)),
      bundle_record("payroll_entry_processing_event", aire_entry_processing_event(302, payroll_batch_id: 101, source_time_entry_id: 501, source_user_uuid: ana_uuid, external_pay_period_id: pay_period.id)),
      bundle_record("payroll_batch_exclusion", aire_payroll_batch_exclusion(401, payroll_batch_id: 101, source_user_id: 11, source_time_entry_id: 502, held_total_hours: "4.00")),
      bundle_record("payroll_obligation_correction", aire_obligation_correction(501, payroll_batch_entry_id: 201, successor_pay_period_id: pay_period.id, batch_checksum: batch_payload["checksum"])),
      bundle_record("payroll_settlement_case", aire_settlement_case(601, origin_payroll_batch_id: 101, source_user_id: 11, origin_payroll_batch_exclusion_id: 401, status: "scheduled", destination_kind: "regular", target_external_pay_period_id: next_pay_period.id)),
      bundle_record("payroll_payment_attestation", aire_payment_attestation(701, user_id: 11, status: "pending_evidence", hours: "3.50")),
      bundle_record("pay_document_delivery", aire_pay_document_delivery(801, user_id: 11)),
      bundle_record("pay_document_item", aire_pay_document_item(802, pay_document_delivery_id: 801, reference: "stmt-ana-2026-11-15", period_start: "2026-11-01", period_end: "2026-11-15")),
      bundle_record("pay_document_request", aire_pay_document_request(803, user_id: 11, status: "open"))
    ]

    snapshot_id = import_snapshot!(records)
    map_worker!(11, ana)

    TenantScope.with_company(company.id) do
      # Dry-run preview writes nothing
      preview = converter.preview(company: company, snapshot_id: snapshot_id)
      expect(preview[:apply]).to be(false)
      expect(preview[:payment_authority]).to be(false)
      expect(preview[:checksum_summary]).to eq(verified: 11, mismatch: 0)
      expect(ExternalWorkforceStatementImport.count).to eq(0)
      expect(ExternalWorkforceStatementRecord.count).to eq(0)
      expect(ExternalWorkforcePayrollObligation.count).to eq(0)

      payroll_items_before = PayrollItem.count
      pay_period_status_before = pay_period.reload.status

      # Execute conversion
      first_run = converter.convert!(company: company, snapshot_id: snapshot_id, authorize: ->(_locked) { admin })
      expect(first_run[:apply]).to be(true)
      expect(first_run[:status]).to eq("completed")
      expect(first_run[:payment_authority]).to be(false)
      expect(first_run[:outcomes]).to eq(created: 11, preserved: 0, updated: 0)
      expect(first_run[:checksum_summary]).to eq(verified: 11, mismatch: 0)

      # Zero payment authority / zero PayrollItem or PayPeriod mutation
      expect(PayrollItem.count).to eq(payroll_items_before)
      expect(pay_period.reload.status).to eq(pay_period_status_before)
      expect(ExternalWorkforceStatementRecord.where(payment_authority: true)).to be_empty
      expect(ExternalWorkforcePayrollObligation.where(payment_authority: true)).to be_empty

      # Structured AuditLog recorded with payment_authority: false
      audit = AuditLog.where(company_id: company.id, action: "external_workforce_history#statements_obligations_converted").sole
      expect(audit.metadata).to include("snapshot_id" => snapshot_id, "payment_authority" => false, "status" => "completed")

      # Retrieve mapped employee-period evidence
      bundle = evidence.employee_period_evidence(company: company, employee_id: ana.id, pay_period_id: pay_period.id)
      expect(bundle[:payment_authority]).to be(false)
      expect(bundle[:original_statements].size).to eq(1)
      expect(bundle[:original_statements].first).to include(
        artifact_reference: "stmt-ana-2026-11-15",
        checksum_status: "verified",
        disposition: "converted",
        payment_authority: false
      )
      expect(bundle[:batches].size).to eq(2) # parent payroll_batch + employee payroll_batch_entry
      expect(bundle[:receipts].size).to eq(2) # parent batch event + employee entry event
      expect(bundle[:exclusions].size).to eq(1)
      expect(bundle[:exclusions].first).to include(disposition: "excluded", checksum_status: "verified")
      expect(bundle[:late_corrections].size).to eq(2) # obligation_correction + carryover entry
      expect(bundle[:open_obligations].size).to eq(1) # settlement_case routed to next_pay_period (linked to pay_period)
      expect(bundle[:open_obligations].first).to include(
        obligation_kind: "open_settlement_case",
        obligation_status: "routed_to_next_period",
        target_pay_period_id: next_pay_period.id,
        payment_authority: false
      )
      expect(bundle[:reconciliation_summary]).to include(checksum_mismatch: 0, payment_authority: false)

      # Unfiltered employee evidence also includes pending_payment_attestation and open_statement_request
      all_emp_evidence = evidence.employee_period_evidence(company: company, employee_id: ana.id)
      expect(all_emp_evidence[:open_obligations].map { |o| o[:obligation_kind] })
        .to contain_exactly("open_settlement_case", "pending_payment_attestation", "open_statement_request")

      # Idempotent retry produces ZERO duplicates, preserves all records, and creates ZERO payment authority
      stmt_count_before = ExternalWorkforceStatementRecord.count
      obl_count_before = ExternalWorkforcePayrollObligation.count
      retry_run = converter.convert!(company: company, snapshot_id: snapshot_id, authorize: ->(_locked) { admin })
      expect(retry_run[:outcomes]).to eq(created: 0, preserved: 11, updated: 0)
      expect(retry_run[:payment_authority]).to be(false)
      expect(ExternalWorkforceStatementRecord.count).to eq(stmt_count_before)
      expect(ExternalWorkforcePayrollObligation.count).to eq(obl_count_before)
      expect(PayrollItem.count).to eq(payroll_items_before)
      expect(pay_period.reload.status).to eq(pay_period_status_before)
    end
  end

  it "reconciles unmapped employees as unresolved_employee and upgrades cleanly after identity mapping without duplicating" do
    snapshot_id = import_snapshot!([
      bundle_record("worker", aire_worker(11, first_name: "Ana", last_name: "Cruz", email: "ana@harborfinch.test")),
      bundle_record("pay_document_delivery", aire_pay_document_delivery(801, user_id: 11)),
      bundle_record("pay_document_item", aire_pay_document_item(802, pay_document_delivery_id: 801)),
      bundle_record("payroll_batch", aire_payroll_batch(101)),
      bundle_record("payroll_settlement_case", aire_settlement_case(601, origin_payroll_batch_id: 101, source_user_id: 11))
    ])

    TenantScope.with_company(company.id) do
      # Worker 11 is still 'proposed' (not yet operator-matched)
      first = converter.convert!(company: company, snapshot_id: snapshot_id, authorize: ->(_locked) { admin })
      expect(first[:counts][:by_disposition]).to include("unresolved_employee" => 2, "converted" => 1)

      stmt = ExternalWorkforceStatementRecord.find_by!(record_kind: "original_statement")
      obl = ExternalWorkforcePayrollObligation.sole
      expect(stmt).to have_attributes(employee_id: nil, disposition: "unresolved_employee", reconciliation_status: "pending_review")
      expect(obl).to have_attributes(employee_id: nil, disposition: "unresolved_employee", reconciliation_status: "pending_review")

      # Operator completes identity mapping, then retries conversion
      map_worker!(11, ana)
      second = converter.convert!(company: company, snapshot_id: snapshot_id, authorize: ->(_locked) { admin })
      expect(second[:outcomes]).to eq(created: 0, preserved: 1, updated: 2)
      expect(ExternalWorkforceStatementRecord.where(record_kind: "original_statement").count).to eq(1)
      expect(ExternalWorkforcePayrollObligation.count).to eq(1)
      expect(stmt.reload).to have_attributes(employee_id: ana.id, disposition: "converted", reconciliation_status: "reconciled")
      expect(obl.reload).to have_attributes(employee_id: ana.id, disposition: "converted", reconciliation_status: "reconciled")
    end
  end

  it "fails closed by flagging checksum_mismatch on corrupted embedded checksums and conflicting refreshed snapshots without overwriting original_checksum" do
    bad_batch = aire_payroll_batch(101, checksum: "f" * 64) # does not match inner payload SHA-256
    snapshot_v1 = import_snapshot!([
      bundle_record("worker", aire_worker(11, first_name: "Ana", last_name: "Cruz", email: "ana@harborfinch.test")),
      bundle_record("payroll_batch", bad_batch),
      bundle_record("payroll_batch_entry", aire_payroll_batch_entry(201, payroll_batch_id: 101, source_user_id: 11)),
      bundle_record("payroll_obligation_correction", aire_obligation_correction(501, payroll_batch_entry_id: 201,
        successor_pay_period_id: pay_period.id, batch_checksum: "a" * 64)),
      bundle_record("pay_document_delivery", aire_pay_document_delivery(801, user_id: 11)),
      bundle_record("pay_document_item", aire_pay_document_item(802, pay_document_delivery_id: 801, reference: "stmt-v1"))
    ], snapshot_key: "aire-v1-mismatch")
    map_worker!(11, ana)

    TenantScope.with_company(company.id) do
      run_v1 = converter.convert!(company: company, snapshot_id: snapshot_v1, authorize: ->(_locked) { admin })
      expect(run_v1[:status]).to eq("completed_with_mismatches")
      expect(run_v1[:checksum_summary][:mismatch]).to eq(2) # bad batch payload checksum + correction batch_checksum mismatch

      batch_row = ExternalWorkforceStatementRecord.find_by!(source_record_id: "payroll_batch:101")
      expect(batch_row).to have_attributes(checksum_status: "mismatch", disposition: "checksum_mismatch", reconciliation_status: "checksum_mismatch")
      expect(batch_row.summary_evidence["checksum_mismatch_reasons"]).to include("batch_payload_checksum_mismatch")

      corr_row = ExternalWorkforceStatementRecord.find_by!(source_record_id: "payroll_obligation_correction:501")
      expect(corr_row).to have_attributes(checksum_status: "mismatch", disposition: "checksum_mismatch")
      expect(corr_row.summary_evidence["checksum_mismatch_reasons"]).to include("correction_batch_checksum_mismatch")

      stmt_row = ExternalWorkforceStatementRecord.find_by!(source_record_id: "pay_document_item:802")
      original_sha = stmt_row.original_checksum
      expect(stmt_row.checksum_status).to eq("verified")

      # Refreshed snapshot presents the SAME pay_document_item:802 with altered content -> flags checksum_mismatch and preserves original_checksum!
      Dir.mktmpdir("ewh-p314-v2") do |dir_v2|
        snapshot_v2 = import_snapshot!([
          bundle_record("worker", aire_worker(11, first_name: "Ana", last_name: "Cruz", email: "ana@harborfinch.test")),
          bundle_record("pay_document_delivery", aire_pay_document_delivery(801, user_id: 11)),
          bundle_record("pay_document_item", aire_pay_document_item(802, pay_document_delivery_id: 801, reference: "stmt-v2-tampered"))
        ], snapshot_key: "aire-v2-conflict", dir: dir_v2)

        run_v2 = converter.convert!(company: company, snapshot_id: snapshot_v2, authorize: ->(_locked) { admin })
        expect(run_v2[:status]).to eq("completed_with_mismatches")
        expect(run_v2[:outcomes]).to eq(created: 0, preserved: 0, updated: 1)

        stmt_row.reload
        expect(stmt_row.original_checksum).to eq(original_sha)
        expect(stmt_row.checksum_status).to eq("mismatch")
        expect(stmt_row.disposition).to eq("checksum_mismatch")
        expect(stmt_row.summary_evidence.dig("checksum_conflict", "preserved_original_checksum")).to eq(original_sha)
      end
    end
  end
end
