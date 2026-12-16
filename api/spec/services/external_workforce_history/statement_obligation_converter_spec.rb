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

  def import_snapshot!(records, snapshot_key: "aire-p314-#{SecureRandom.hex(3)}", dir: bundle_dir, overrides: {})
    write_bundle(dir, records: records, snapshot_key: snapshot_key, chunk_size: 10, overrides: overrides)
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
      expect(bundle[:open_obligations].map { |o| o[:obligation_kind] })
        .to contain_exactly("open_settlement_case", "pending_payment_attestation")
      settlement_obl = bundle[:open_obligations].find { |o| o[:obligation_kind] == "open_settlement_case" }
      expect(settlement_obl).to include(
        obligation_kind: "open_settlement_case",
        obligation_status: "routed_to_next_period",
        target_pay_period_id: next_pay_period.id,
        payment_authority: false
      )
      attestation_obl = bundle[:open_obligations].find { |o| o[:obligation_kind] == "pending_payment_attestation" }
      expect(attestation_obl).to include(
        obligation_kind: "pending_payment_attestation",
        obligation_status: "pending_evidence",
        pay_period_id: nil,
        original_work_date: "2026-11-06",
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
      original_snapshot_record_id = stmt_row.snapshot_record_id
      original_snapshot_id = stmt_row.external_workforce_snapshot_id
      expect(stmt_row.checksum_status).to eq("verified")

      # Refreshed snapshot presents the SAME pay_document_item:802 with altered content -> flags checksum_mismatch
      # while preserving v1's original_checksum, snapshot_record_id, artifact_reference, employee_id, pay_period_id, and summary_evidence!
      Dir.mktmpdir("ewh-p314-v2") do |dir_v2|
        snapshot_v2 = import_snapshot!([
          bundle_record("worker", aire_worker(11, first_name: "Ana", last_name: "Cruz", email: "ana@harborfinch.test")),
          bundle_record("pay_document_delivery", aire_pay_document_delivery(801, user_id: 11)),
          bundle_record("pay_document_item", aire_pay_document_item(802, pay_document_delivery_id: 801, reference: "stmt-v2-tampered"))
        ], snapshot_key: "aire-v2-conflict", dir: dir_v2, overrides: { "exported_at" => "2026-12-08T09:00:00Z" })

        run_v2 = converter.convert!(company: company, snapshot_id: snapshot_v2, authorize: ->(_locked) { admin })
        expect(run_v2[:status]).to eq("completed_with_mismatches")
        expect(run_v2[:outcomes]).to eq(created: 0, preserved: 0, updated: 1)

        stmt_row.reload
        expect(stmt_row.original_checksum).to eq(original_sha)
        expect(stmt_row.snapshot_record_id).to eq(original_snapshot_record_id)
        expect(stmt_row.external_workforce_snapshot_id).to eq(original_snapshot_id)
        expect(stmt_row.artifact_reference).to eq("stmt-v1")
        expect(stmt_row.employee_id).to eq(ana.id)
        expect(stmt_row.pay_period_id).to eq(pay_period.id)
        expect(stmt_row.summary_evidence["reference"]).to eq("stmt-v1")
        expect(stmt_row.checksum_status).to eq("mismatch")
        expect(stmt_row.disposition).to eq("checksum_mismatch")
        expect(stmt_row.summary_evidence.dig("checksum_conflict", "preserved_original_checksum")).to eq(original_sha)
        expect(stmt_row.summary_evidence.dig("checksum_conflict", "conflicting_snapshot_id")).to eq(snapshot_v2)
        expect(stmt_row.summary_evidence.dig("checksum_conflict", "conflicting_snapshot_record_id")).to be_present
        expect(stmt_row.summary_evidence.dig("checksum_conflict", "conflicting_checksum")).not_to eq(original_sha)

        # Re-converting the older v1 snapshot NEVER clears the mismatch recorded by v2!
        replay_v1 = converter.convert!(company: company, snapshot_id: snapshot_v1, authorize: ->(_locked) { admin })
        expect(replay_v1[:stale_snapshot_ignored]).to be >= 1
        stmt_row.reload
        expect(stmt_row.checksum_status).to eq("mismatch")
        expect(stmt_row.disposition).to eq("checksum_mismatch")
        expect(stmt_row.snapshot_record_id).to eq(original_snapshot_record_id)
      end
    end
  end

  it "verifies genuine AIRE float-canonicalized batches and exact canonical_payload_json while still catching tampering and import mismatches" do
    # Build a real AIRE Payroll::BatchBuilder payload where hours/thresholds were hashed as Ruby Floats
    # while schema_version stayed string "2.0", and p3.12 exported decimals as strings.
    aire_float_canonical = ->(value) do
      case value
      when Hash
        value.each_with_object({}) { |(k, v), out| out[k.to_s] = aire_float_canonical.call(v) }.sort.to_h
      when Array
        value.map { |child| aire_float_canonical.call(child) }
      else
        value
      end
    end

    aire_float_inner = {
      "schema_version" => "2.0",
      "batch_id" => "batch_aire_real_1",
      "overtime_policy" => {
        "schema_version" => "2.0",
        "calculation" => "weekly_only",
        "weekly_threshold_hours" => 40.0,
        "workweek_start" => "sunday",
        "time_zone" => "Pacific/Guam"
      },
      "employees" => [
        {
          "source_user_id" => "11",
          "display_name" => "Ana Cruz",
          "total_hours" => 37.5,
          "regular_hours" => 37.5,
          "overtime_hours" => 0.0
        }
      ],
      "summary" => {
        "employee_count" => 1,
        "total_hours" => 37.5,
        "regular_hours" => 37.5,
        "overtime_hours" => 0.0
      }
    }
    aire_canonical_json_str = JSON.generate(aire_float_canonical.call(aire_float_inner))
    aire_real_checksum = Digest::SHA256.hexdigest(aire_canonical_json_str)

    # Snapshot payload has all floats converted to decimal strings per p3.12 contract
    stringified_inner = {
      "schema_version" => "2.0",
      "batch_id" => "batch_aire_real_1",
      "overtime_policy" => {
        "schema_version" => "2.0",
        "calculation" => "weekly_only",
        "weekly_threshold_hours" => "40.0",
        "workweek_start" => "sunday",
        "time_zone" => "Pacific/Guam"
      },
      "employees" => [
        {
          "source_user_id" => "11",
          "display_name" => "Ana Cruz",
          "total_hours" => "37.50",
          "regular_hours" => "37.50",
          "overtime_hours" => "0.00"
        }
      ],
      "summary" => {
        "employee_count" => 1,
        "total_hours" => "37.50",
        "regular_hours" => "37.50",
        "overtime_hours" => "0.00"
      }
    }

    tampered_inner = stringified_inner.deep_dup
    tampered_inner["employees"][0]["total_hours"] = "38.50"

    fake_import = instance_double(
      TimeTrackingImport,
      external_batch_id: "batch_import_mismatch",
      external_batch_checksum: "b" * 64
    )
    import_chain = double("TimeTrackingImportChain")
    allow(TimeTrackingImport).to receive(:where).with(company_id: company.id).and_return(import_chain)
    allow(import_chain).to receive_message_chain(:where, :not, :select, :index_by).and_return(
      "batch_import_mismatch" => fake_import
    )

    snapshot_id = import_snapshot!([
      bundle_record("worker", aire_worker(11, first_name: "Ana", last_name: "Cruz")),
      # 1. Genuine AIRE float-canonicalized batch without canonical_payload_json
      bundle_record("payroll_batch", aire_payroll_batch(101, public_id: "batch_aire_real_1", inner_payload: stringified_inner, checksum: aire_real_checksum)),
      # 2. Genuine AIRE batch with exact canonical_payload_json
      bundle_record("payroll_batch", aire_payroll_batch(102, public_id: "batch_aire_exact_json", inner_payload: stringified_inner, checksum: aire_real_checksum, canonical_payload_json: aire_canonical_json_str)),
      # 3. Tampered float-canonicalized batch (hours altered from 37.50 to 38.50)
      bundle_record("payroll_batch", aire_payroll_batch(103, public_id: "batch_aire_tampered", inner_payload: tampered_inner, checksum: aire_real_checksum)),
      # 4. Tampered inner payload paired with original canonical_payload_json (numeric divergence caught!)
      bundle_record("payroll_batch", aire_payroll_batch(104, public_id: "batch_aire_canonical_diverge", inner_payload: tampered_inner, checksum: aire_real_checksum, canonical_payload_json: aire_canonical_json_str)),
      # 5. Valid float-canonicalized batch whose checksum disagrees with Cornerstone TimeTrackingImport
      bundle_record("payroll_batch", aire_payroll_batch(105, public_id: "batch_import_mismatch", inner_payload: stringified_inner, checksum: aire_real_checksum))
    ], snapshot_key: "aire-float-canon")

    TenantScope.with_company(company.id) do
      result = converter.convert!(company: company, snapshot_id: snapshot_id, authorize: ->(_locked) { admin })
      expect(result[:status]).to eq("completed_with_mismatches")

      real_row = ExternalWorkforceStatementRecord.find_by!(source_record_id: "payroll_batch:101")
      expect(real_row).to have_attributes(checksum_status: "verified", disposition: "converted", reconciliation_status: "reconciled")
      expect(real_row.summary_evidence["batch_checksum_verification"]).to eq("verified_via_canonical_float")

      exact_row = ExternalWorkforceStatementRecord.find_by!(source_record_id: "payroll_batch:102")
      expect(exact_row).to have_attributes(checksum_status: "verified", disposition: "converted", reconciliation_status: "reconciled")
      expect(exact_row.summary_evidence["batch_checksum_verification"]).to eq("verified_exact_canonical_json")

      tampered_row = ExternalWorkforceStatementRecord.find_by!(source_record_id: "payroll_batch:103")
      expect(tampered_row).to have_attributes(checksum_status: "mismatch", disposition: "checksum_mismatch")
      expect(tampered_row.summary_evidence["checksum_mismatch_reasons"]).to include("batch_payload_checksum_mismatch")

      diverge_row = ExternalWorkforceStatementRecord.find_by!(source_record_id: "payroll_batch:104")
      expect(diverge_row).to have_attributes(checksum_status: "mismatch", disposition: "checksum_mismatch")
      expect(diverge_row.summary_evidence["checksum_mismatch_reasons"]).to include("batch_payload_checksum_mismatch")

      import_mismatch_row = ExternalWorkforceStatementRecord.find_by!(source_record_id: "payroll_batch:105")
      expect(import_mismatch_row).to have_attributes(checksum_status: "mismatch", disposition: "checksum_mismatch")
      expect(import_mismatch_row.summary_evidence["checksum_mismatch_reasons"]).to include("cornerstone_import_checksum_mismatch")
    end
  end

  describe "genuine AIRE batches whose export rendered the numbers differently" do
    # AIRE hashes Payroll::CanonicalPayload: sorted keys, every hours value a Ruby Float.
    let(:aire_inner) do
      {
        "schema_version" => "2.0", "batch_id" => "AIRE-PAY-20261120-REAL", "source" => "aire_services",
        "overtime_policy" => { "schema_version" => "2.0", "calculation" => "weekly_only", "weekly_threshold_hours" => 40.0,
                               "workweek_start" => "sunday", "time_zone" => "Pacific/Guam" },
        "employees" => [ { "source_user_id" => "11", "display_name" => "Ana Cruz", "total_hours" => 37.5, "regular_hours" => 37.5, "overtime_hours" => 0.0,
                           "adjustments" => [ { "line_key" => "category:4|user:11|date:2026-11-03", "total_hours" => 8.0, "regular_hours" => 8.0,
                                                "overtime_hours" => 0.0, "source_time_entry_version" => 0 } ] } ],
        "exclusions" => [ { "reason" => "denied_approval", "held_total_hours" => 5.25, "held_regular_hours" => 5.25, "held_overtime_hours" => 0.0 } ],
        "issues" => { "denied_approval_count" => 1, "missing_category_count" => 0 },
        "summary" => { "employee_count" => 1, "total_hours" => 37.5, "regular_hours" => 37.5, "overtime_hours" => 0.0 }
      }
    end
    let(:aire_checksum) { TimeTracking::CanonicalPayload.checksum(aire_inner) }

    # Re-renders every Float the way an exporter might: whole numbers as integers, or BigDecimal#to_s.
    def rendered(value, &render)
      case value
      when Hash then value.transform_values { |child| rendered(child, &render) }
      when Array then value.map { |child| rendered(child, &render) }
      when Float then render.call(value)
      else value
      end
    end

    def tamper(inner)
      inner.deep_dup.tap { |copy| copy["employees"][0]["adjustments"][0]["total_hours"] = copy["employees"][0]["adjustments"][0]["total_hours"].is_a?(String) ? "0.9e1" : 9 }
    end

    def batch_rows(snapshot_key)
      snapshot_id = import_snapshot!(yield, snapshot_key: snapshot_key)
      TenantScope.with_company(company.id) do
        converter.convert!(company: company, snapshot_id: snapshot_id, authorize: ->(_locked) { admin })
        ExternalWorkforceStatementRecord.where(company_id: company.id, record_kind: "payroll_batch").index_by(&:source_record_id)
      end
    end

    it "verifies whole-number hours exported as integers, BigDecimal text and a JSON-text payload, and still refuses each one tampered" do
      as_integers = rendered(aire_inner) { |float| float == float.floor ? float.to_i : float.to_s }
      # Plain Ruby's BigDecimal#to_s (an exporter without ActiveSupport) prints scientific form.
      as_bigdecimal_text = rendered(aire_inner) { |float| BigDecimal(float.to_s).to_s("E") }
      expect(as_bigdecimal_text.dig("summary", "total_hours")).to eq("0.375e2")
      as_json_text = JSON.generate(aire_inner)

      rows = batch_rows("aire-batch-renderings") do
        [
          bundle_record("payroll_batch", aire_payroll_batch(201, public_id: "b_integers", inner_payload: as_integers, checksum: aire_checksum)),
          bundle_record("payroll_batch", aire_payroll_batch(202, public_id: "b_bigdecimal", inner_payload: as_bigdecimal_text, checksum: aire_checksum)),
          bundle_record("payroll_batch", aire_payroll_batch(203, public_id: "b_json_text", inner_payload: as_json_text, checksum: aire_checksum)),
          bundle_record("payroll_batch", aire_payroll_batch(211, public_id: "b_integers_tampered", inner_payload: tamper(as_integers), checksum: aire_checksum)),
          bundle_record("payroll_batch", aire_payroll_batch(212, public_id: "b_bigdecimal_tampered", inner_payload: tamper(as_bigdecimal_text), checksum: aire_checksum)),
          bundle_record("payroll_batch", aire_payroll_batch(213, public_id: "b_json_text_tampered", inner_payload: JSON.generate(tamper(aire_inner)), checksum: aire_checksum))
        ]
      end

      %w[201 202 203].each do |id|
        expect(rows["payroll_batch:#{id}"]).to have_attributes(checksum_status: "verified", disposition: "converted", reconciliation_status: "reconciled")
        expect(rows["payroll_batch:#{id}"].summary_evidence["batch_checksum_verification"]).to eq("verified_via_canonical_float")
        expect(rows["payroll_batch:#{id}"].summary_evidence["checksum_mismatch_reasons"]).to be_blank
      end
      %w[211 212 213].each do |id|
        expect(rows["payroll_batch:#{id}"]).to have_attributes(checksum_status: "mismatch", disposition: "checksum_mismatch")
        expect(rows["payroll_batch:#{id}"].summary_evidence["checksum_mismatch_reasons"]).to include("batch_payload_checksum_mismatch")
      end
    end

    it "verifies a non-empty payload against the batch Cornerstone already received and checked, and refuses it once a value differs" do
      # A float key outside the known list and a decimal-looking text value defeat both float re-renderings.
      inner = aire_inner.merge("late_hours" => 1.5, "policy_revision" => "1.0")
      checksum = TimeTracking::CanonicalPayload.checksum(inner)
      exported = rendered(inner, &:to_s)
      exported_scientific = rendered(inner) { |float| BigDecimal(float.to_s).to_s("E") }
      expect(exported_scientific["late_hours"]).to eq("0.15e1")
      stored = ->(public_id) { instance_double(TimeTrackingImport, external_batch_id: public_id, external_batch_checksum: checksum, raw_payload: inner.merge("export" => { "checksum" => checksum })) }
      chain = double("TimeTrackingImportChain")
      allow(TimeTrackingImport).to receive(:where).with(company_id: company.id).and_return(chain)
      allow(chain).to receive_message_chain(:where, :not, :select, :index_by).and_return(
        %w[b_import b_import_tampered b_import_scientific b_import_scientific_tampered b_import_scientific_lossy].to_h { |id| [ id, stored.call(id) ] }
      )

      rows = batch_rows("aire-batch-import-backed") do
        [
          bundle_record("payroll_batch", aire_payroll_batch(301, public_id: "b_import", inner_payload: exported, checksum: checksum)),
          bundle_record("payroll_batch", aire_payroll_batch(302, public_id: "b_import_tampered", inner_payload: exported.merge("late_hours" => "2.5"), checksum: checksum)),
          bundle_record("payroll_batch", aire_payroll_batch(303, public_id: "b_no_import", inner_payload: exported, checksum: checksum)),
          bundle_record("payroll_batch", aire_payroll_batch(304, public_id: "b_import_scientific", inner_payload: exported_scientific, checksum: checksum)),
          bundle_record("payroll_batch", aire_payroll_batch(305, public_id: "b_import_scientific_tampered", inner_payload: exported_scientific.merge("late_hours" => "0.25e1"), checksum: checksum)),
          # Rounds to the same Float as 1.5 but is a different number.
          bundle_record("payroll_batch", aire_payroll_batch(306, public_id: "b_import_scientific_lossy", inner_payload: exported_scientific.merge("late_hours" => "0.15000000000000000001e1"), checksum: checksum))
        ]
      end

      expect(rows["payroll_batch:301"]).to have_attributes(checksum_status: "verified", disposition: "converted")
      expect(rows["payroll_batch:301"].summary_evidence["batch_checksum_verification"]).to eq("verified_via_cornerstone_import")
      expect(rows["payroll_batch:302"]).to have_attributes(checksum_status: "mismatch", disposition: "checksum_mismatch")
      expect(rows["payroll_batch:302"].summary_evidence["checksum_mismatch_reasons"]).to include("batch_payload_checksum_mismatch")
      # Without Cornerstone's own copy there is nothing to check it against, so it still fails closed.
      expect(rows["payroll_batch:303"]).to have_attributes(checksum_status: "mismatch", disposition: "checksum_mismatch")
      expect(rows["payroll_batch:304"]).to have_attributes(checksum_status: "verified", disposition: "converted")
      expect(rows["payroll_batch:304"].summary_evidence["batch_checksum_verification"]).to eq("verified_via_cornerstone_import")
      %w[305 306].each do |id|
        expect(rows["payroll_batch:#{id}"]).to have_attributes(checksum_status: "mismatch", disposition: "checksum_mismatch")
        expect(rows["payroll_batch:#{id}"].summary_evidence["checksum_mismatch_reasons"]).to include("batch_payload_checksum_mismatch")
      end
    end

    it "refuses an altered number that rounds to the same Float as the genuine one" do
      # 37.50000000000000001 is not 37.5, but both become the Float 37.5.
      expect(BigDecimal("37.50000000000000001").to_f).to eq(37.5)
      genuine = rendered(aire_inner, &:to_s)
      altered = genuine.deep_dup.tap { |copy| copy["summary"]["total_hours"] = "37.50000000000000001" }
      altered_scientific = genuine.deep_dup.tap { |copy| copy["summary"]["total_hours"] = "0.3750000000000000001e2" }
      overflowing = genuine.deep_dup.tap { |copy| copy["summary"]["overtime_hours"] = "1.0e400" }

      rows = batch_rows("aire-batch-lossy") do
        [
          bundle_record("payroll_batch", aire_payroll_batch(401, public_id: "b_genuine", inner_payload: genuine, checksum: aire_checksum)),
          bundle_record("payroll_batch", aire_payroll_batch(402, public_id: "b_altered", inner_payload: altered, checksum: aire_checksum)),
          bundle_record("payroll_batch", aire_payroll_batch(403, public_id: "b_altered_scientific", inner_payload: altered_scientific, checksum: aire_checksum)),
          bundle_record("payroll_batch", aire_payroll_batch(404, public_id: "b_overflowing", inner_payload: overflowing, checksum: aire_checksum))
        ]
      end

      expect(rows["payroll_batch:401"]).to have_attributes(checksum_status: "verified", disposition: "converted")
      %w[402 403 404].each do |id|
        expect(rows["payroll_batch:#{id}"]).to have_attributes(checksum_status: "mismatch", disposition: "checksum_mismatch")
        expect(rows["payroll_batch:#{id}"].summary_evidence["checksum_mismatch_reasons"]).to include("batch_payload_checksum_mismatch")
      end
    end

    it "refuses an integer beyond 2^53 that only matches the genuine Float approximately, and a lossy literal in JSON text" do
      expect(9_007_199_254_740_993.to_f).to eq(9_007_199_254_740_992.0)
      inner = aire_inner.merge("late_hours" => 9_007_199_254_740_992.0)
      checksum = TimeTracking::CanonicalPayload.checksum(inner)
      stored = instance_double(TimeTrackingImport, external_batch_id: "b_big_import", external_batch_checksum: checksum, raw_payload: inner.merge("export" => { "checksum" => checksum }))
      chain = double("TimeTrackingImportChain")
      allow(TimeTrackingImport).to receive(:where).with(company_id: company.id).and_return(chain)
      allow(chain).to receive_message_chain(:where, :not, :select, :index_by).and_return("b_big_import" => stored)
      big_known = aire_inner.deep_dup.tap { |copy| copy["summary"]["total_hours"] = 9_007_199_254_740_992.0 }
      big_known_checksum = TimeTracking::CanonicalPayload.checksum(big_known)
      lossy_text = JSON.generate(aire_inner.deep_dup.tap { |copy| copy["summary"]["total_hours"] = "__LOSSY__" }).sub('"__LOSSY__"', "37.50000000000000001")
      expect(JSON.parse(lossy_text).dig("summary", "total_hours")).to eq(37.5)

      rows = batch_rows("aire-batch-big-integers") do
        [
          bundle_record("payroll_batch", aire_payroll_batch(601, public_id: "b_big_import", inner_payload: rendered(inner, &:to_s).merge("late_hours" => 9_007_199_254_740_993), checksum: checksum)),
          bundle_record("payroll_batch", aire_payroll_batch(602, public_id: "b_big_known_key",
            inner_payload: rendered(big_known, &:to_s).tap { |copy| copy["summary"]["total_hours"] = 9_007_199_254_740_993 }, checksum: big_known_checksum)),
          bundle_record("payroll_batch", aire_payroll_batch(603, public_id: "b_lossy_json_text", inner_payload: lossy_text, checksum: aire_checksum)),
          # Control: the exact integer still verifies at a known float key.
          bundle_record("payroll_batch", aire_payroll_batch(604, public_id: "b_big_known_exact",
            inner_payload: rendered(big_known, &:to_s).tap { |copy| copy["summary"]["total_hours"] = 9_007_199_254_740_992 }, checksum: big_known_checksum))
        ]
      end

      %w[601 602 603].each do |id|
        expect(rows["payroll_batch:#{id}"]).to have_attributes(checksum_status: "mismatch", disposition: "checksum_mismatch")
        expect(rows["payroll_batch:#{id}"].summary_evidence["checksum_mismatch_reasons"]).to include("batch_payload_checksum_mismatch")
      end
      expect(rows["payroll_batch:604"]).to have_attributes(checksum_status: "verified", disposition: "converted")
    end

    it "refuses canonical JSON whose literals no Float holds exactly, with or without an inner payload" do
      lossy_text = JSON.generate(TimeTracking::CanonicalPayload.canonicalize(aire_inner)).sub('"total_hours":37.5}', '"total_hours":37.50000000000000001}')
      overflow_text = JSON.generate(TimeTracking::CanonicalPayload.canonicalize(aire_inner)).sub('"total_hours":37.5}', '"total_hours":1.0e400}')
      expect(lossy_text).to include(":37.50000000000000001}")
      expect(overflow_text).to include(":1.0e400}")
      genuine = rendered(aire_inner, &:to_s)

      rows = batch_rows("aire-batch-lossy-canonical") do
        [
          # Hashes match the text itself, so only the literal check can refuse them.
          bundle_record("payroll_batch", aire_payroll_batch(701, public_id: "b_lossy_canonical", inner_payload: genuine,
            checksum: ExternalWorkforceHistory::Contract.sha256(lossy_text), canonical_payload_json: lossy_text)),
          bundle_record("payroll_batch", aire_payroll_batch(702, public_id: "b_overflow_canonical_absent",
            checksum: ExternalWorkforceHistory::Contract.sha256(overflow_text), canonical_payload_json: overflow_text).except("payload")),
          # Control: the genuine canonical text still verifies against the same snapshot payload.
          bundle_record("payroll_batch", aire_payroll_batch(703, public_id: "b_genuine_canonical", inner_payload: genuine, checksum: aire_checksum,
            canonical_payload_json: JSON.generate(TimeTracking::CanonicalPayload.canonicalize(aire_inner))))
        ]
      end

      %w[701 702].each do |id|
        expect(rows["payroll_batch:#{id}"]).to have_attributes(checksum_status: "mismatch", disposition: "checksum_mismatch")
        expect(rows["payroll_batch:#{id}"].summary_evidence["checksum_mismatch_reasons"]).to include("batch_payload_checksum_mismatch")
      end
      expect(rows["payroll_batch:703"]).to have_attributes(checksum_status: "verified")
      expect(rows["payroll_batch:703"].summary_evidence["batch_checksum_verification"]).to eq("verified_exact_canonical_json")
    end

    it "refuses a supplied payload that is not a JSON object, even with a matching import or canonical JSON" do
      canonical_text = JSON.generate(TimeTracking::CanonicalPayload.canonicalize(aire_inner))
      imported = ->(public_id) { instance_double(TimeTrackingImport, external_batch_id: public_id, external_batch_checksum: aire_checksum, raw_payload: aire_inner.merge("export" => { "checksum" => aire_checksum })) }
      chain = double("TimeTrackingImportChain")
      allow(TimeTrackingImport).to receive(:where).with(company_id: company.id).and_return(chain)
      allow(chain).to receive_message_chain(:where, :not, :select, :index_by).and_return(
        "b_malformed" => imported.call("b_malformed"), "b_array_text" => imported.call("b_array_text"), "b_absent" => imported.call("b_absent")
      )

      rows = batch_rows("aire-batch-invalid-inner") do
        [
          bundle_record("payroll_batch", aire_payroll_batch(501, public_id: "b_malformed", inner_payload: "{\"employees\": [", checksum: aire_checksum)),
          bundle_record("payroll_batch", aire_payroll_batch(502, public_id: "b_array_text", inner_payload: "[1, 2]", checksum: aire_checksum)),
          bundle_record("payroll_batch", aire_payroll_batch(503, public_id: "b_list_canonical", inner_payload: [ "tampered" ], checksum: aire_checksum,
            canonical_payload_json: canonical_text)),
          bundle_record("payroll_batch", aire_payroll_batch(504, public_id: "b_text_canonical", inner_payload: "not json", checksum: aire_checksum,
            canonical_payload_json: canonical_text)),
          # Controls: no payload at all still verifies through the import and through canonical JSON.
          bundle_record("payroll_batch", aire_payroll_batch(505, public_id: "b_absent", checksum: aire_checksum).except("payload")),
          bundle_record("payroll_batch", aire_payroll_batch(506, public_id: "b_absent_canonical", checksum: aire_checksum, canonical_payload_json: canonical_text).except("payload"))
        ]
      end

      %w[501 502 503 504].each do |id|
        expect(rows["payroll_batch:#{id}"]).to have_attributes(checksum_status: "mismatch", disposition: "checksum_mismatch")
        expect(rows["payroll_batch:#{id}"].summary_evidence["checksum_mismatch_reasons"]).to include("batch_payload_checksum_mismatch")
      end
      expect(rows["payroll_batch:505"]).to have_attributes(checksum_status: "verified")
      expect(rows["payroll_batch:505"].summary_evidence["batch_checksum_verification"]).to eq("verified_via_cornerstone_import")
      expect(rows["payroll_batch:506"]).to have_attributes(checksum_status: "verified")
      expect(rows["payroll_batch:506"].summary_evidence["batch_checksum_verification"]).to eq("verified_exact_canonical_json")
    end
  end

  it "allows normal AIRE metadata and forward lifecycle transitions without false mismatches and refuses stale-snapshot rollback" do
    settlement_public_id = SecureRandom.uuid
    snapshot_v1 = import_snapshot!([
      bundle_record("worker", aire_worker(11, first_name: "Ana", last_name: "Cruz", email: "ana@harborfinch.test")),
      bundle_record("payroll_batch", aire_payroll_batch(101)),
      bundle_record("pay_document_delivery", aire_pay_document_delivery(801, user_id: 11, email_status: "pending")),
      bundle_record("pay_document_item", aire_pay_document_item(802, pay_document_delivery_id: 801, download_count: 1).merge("updated_at" => "2026-11-20T12:00:00Z")),
      bundle_record("payroll_settlement_case", aire_settlement_case(601, origin_payroll_batch_id: 101, source_user_id: 11, status: "open", public_id: settlement_public_id).merge("updated_at" => "2026-11-20T12:00:00Z"))
    ], snapshot_key: "aire-lifecycle-v1", overrides: { "exported_at" => "2026-12-07T09:00:00Z" })
    map_worker!(11, ana)

    TenantScope.with_company(company.id) do
      converter.convert!(company: company, snapshot_id: snapshot_v1, authorize: ->(_locked) { admin })

      stmt = ExternalWorkforceStatementRecord.find_by!(source_record_id: "pay_document_item:802")
      obl = ExternalWorkforcePayrollObligation.find_by!(source_record_id: "payroll_settlement_case:601")
      v1_stmt_sha = stmt.original_checksum
      v1_stmt_rec_id = stmt.snapshot_record_id
      v1_obl_sha = obl.original_checksum
      v1_obl_rec_id = obl.snapshot_record_id
      expect(obl.obligation_status).to eq("open")

      # v2 advances download_count (1 -> 3), email_status (pending -> sent), settlement status (open -> settled), and updated_at
      Dir.mktmpdir("ewh-p314-lifecycle-v2") do |dir_v2|
        snapshot_v2 = import_snapshot!([
          bundle_record("worker", aire_worker(11, first_name: "Ana", last_name: "Cruz", email: "ana@harborfinch.test")),
          bundle_record("payroll_batch", aire_payroll_batch(101)),
          bundle_record("pay_document_delivery", aire_pay_document_delivery(801, user_id: 11, email_status: "sent")),
          bundle_record("pay_document_item", aire_pay_document_item(802, pay_document_delivery_id: 801, download_count: 3).merge("updated_at" => "2026-11-25T12:00:00Z")),
          bundle_record("payroll_settlement_case", aire_settlement_case(601, origin_payroll_batch_id: 101, source_user_id: 11, status: "settled", public_id: settlement_public_id).merge("updated_at" => "2026-11-25T12:00:00Z"))
        ], snapshot_key: "aire-lifecycle-v2", dir: dir_v2, overrides: { "exported_at" => "2026-12-08T09:00:00Z" })

        run_v2 = converter.convert!(company: company, snapshot_id: snapshot_v2, authorize: ->(_locked) { admin })
        expect(run_v2[:status]).to eq("completed")
        expect(run_v2[:checksum_summary][:mismatch]).to eq(0)

        stmt.reload
        expect(stmt).to have_attributes(
          original_checksum: v1_stmt_sha,
          snapshot_record_id: v1_stmt_rec_id,
          checksum_status: "verified",
          disposition: "converted"
        )
        expect(stmt.summary_evidence).to include("download_count" => 3, "email_status" => "sent")

        obl.reload
        expect(obl).to have_attributes(
          original_checksum: v1_obl_sha,
          snapshot_record_id: v1_obl_rec_id,
          obligation_status: "settled",
          checksum_status: "verified",
          disposition: "converted"
        )
        expect(obl.open_obligation?).to be(false)

        # Idempotent retry of v2 produces zero updates and zero false mismatches
        retry_v2 = converter.convert!(company: company, snapshot_id: snapshot_v2, authorize: ->(_locked) { admin })
        expect(retry_v2[:status]).to eq("completed")
        expect(retry_v2[:outcomes]).to eq(created: 0, preserved: 3, updated: 0)

        # Replaying the older v1 snapshot MUST NOT revert settled -> open or sent -> pending!
        replay_v1 = converter.convert!(company: company, snapshot_id: snapshot_v1, authorize: ->(_locked) { admin })
        expect(replay_v1[:stale_snapshot_ignored]).to be >= 2
        expect(obl.reload.obligation_status).to eq("settled")
        expect(stmt.reload.summary_evidence).to include("download_count" => 3, "email_status" => "sent")
      end
    end
  end

  it "refuses to reopen a settled obligation when a newer snapshot repeats snapshot 1's original open payload" do
    settlement_public_id = SecureRandom.uuid
    open_case_payload = aire_settlement_case(
      601,
      origin_payroll_batch_id: 101,
      source_user_id: 11,
      status: "open",
      public_id: settlement_public_id
    ).merge("updated_at" => "2026-11-20T12:00:00Z")

    snapshot_v1 = import_snapshot!([
      bundle_record("worker", aire_worker(11, first_name: "Ana", last_name: "Cruz", email: "ana@harborfinch.test")),
      bundle_record("payroll_batch", aire_payroll_batch(101)),
      bundle_record("payroll_settlement_case", open_case_payload)
    ], snapshot_key: "aire-reopen-v1", overrides: { "exported_at" => "2026-12-07T09:00:00Z" })
    map_worker!(11, ana)

    TenantScope.with_company(company.id) do
      converter.convert!(company: company, snapshot_id: snapshot_v1, authorize: ->(_locked) { admin })
      obl = ExternalWorkforcePayrollObligation.find_by!(source_record_id: "payroll_settlement_case:601")
      v1_sha = obl.original_checksum
      expect(obl.obligation_status).to eq("open")

      Dir.mktmpdir("ewh-p314-reopen-v2") do |dir_v2|
        snapshot_v2 = import_snapshot!([
          bundle_record("worker", aire_worker(11, first_name: "Ana", last_name: "Cruz", email: "ana@harborfinch.test")),
          bundle_record("payroll_batch", aire_payroll_batch(101)),
          bundle_record(
            "payroll_settlement_case",
            open_case_payload.merge("status" => "settled", "updated_at" => "2026-11-25T12:00:00Z")
          )
        ], snapshot_key: "aire-reopen-v2", dir: dir_v2, overrides: { "exported_at" => "2026-12-08T09:00:00Z" })

        run_v2 = converter.convert!(company: company, snapshot_id: snapshot_v2, authorize: ->(_locked) { admin })
        expect(run_v2[:status]).to eq("completed")
        expect(obl.reload).to have_attributes(
          obligation_status: "settled",
          checksum_status: "verified",
          original_checksum: v1_sha
        )

        # Snapshot 3 is newer than v2, yet repeats snapshot 1's exact open payload (checksum == original_checksum).
        Dir.mktmpdir("ewh-p314-reopen-v3") do |dir_v3|
          snapshot_v3 = import_snapshot!([
            bundle_record("worker", aire_worker(11, first_name: "Ana", last_name: "Cruz", email: "ana@harborfinch.test")),
            bundle_record("payroll_batch", aire_payroll_batch(101)),
            bundle_record("payroll_settlement_case", open_case_payload)
          ], snapshot_key: "aire-reopen-v3", dir: dir_v3, overrides: { "exported_at" => "2026-12-09T09:00:00Z" })

          run_v3 = converter.convert!(company: company, snapshot_id: snapshot_v3, authorize: ->(_locked) { admin })
          expect(run_v3[:status]).to eq("completed_with_mismatches")
          expect(run_v3[:checksum_summary][:mismatch]).to eq(1)

          obl.reload
          expect(obl).to have_attributes(
            obligation_status: "settled",
            open_obligation?: false,
            checksum_status: "mismatch",
            disposition: "checksum_mismatch",
            reconciliation_status: "checksum_mismatch",
            original_checksum: v1_sha
          )
          expect(obl.evidence_summary["checksum_mismatch_reasons"]).to include("existing_original_checksum_conflict")

          # Retrying snapshot 3 still keeps the obligation settled and mismatched.
          retry_v3 = converter.convert!(company: company, snapshot_id: snapshot_v3, authorize: ->(_locked) { admin })
          expect(retry_v3[:status]).to eq("completed_with_mismatches")
          expect(obl.reload.obligation_status).to eq("settled")
        end
      end
    end
  end

  it "prevents a stale intermediate snapshot B from updating an existing obligation after newer snapshot C preserved A unchanged" do
    settlement_public_id = SecureRandom.uuid
    open_case_payload = aire_settlement_case(
      601,
      origin_payroll_batch_id: 101,
      source_user_id: 11,
      status: "open",
      public_id: settlement_public_id
    )

    snapshot_a = import_snapshot!([
      bundle_record("worker", aire_worker(11, first_name: "Ana", last_name: "Cruz", email: "ana@harborfinch.test")),
      bundle_record("payroll_batch", aire_payroll_batch(101)),
      bundle_record("payroll_settlement_case", open_case_payload)
    ], snapshot_key: "aire-mono-a", overrides: { "exported_at" => "2026-12-07T09:00:00Z" })
    map_worker!(11, ana)

    TenantScope.with_company(company.id) do
      run_a = converter.convert!(company: company, snapshot_id: snapshot_a, authorize: ->(_locked) { admin })
      expect(run_a[:status]).to eq("completed")

      obl = ExternalWorkforcePayrollObligation.find_by!(source_record_id: "payroll_settlement_case:601")
      expect(obl).to have_attributes(obligation_status: "open", external_workforce_snapshot_id: snapshot_a)

      # Snapshot C (T3) preserves obligation 601 unchanged, so its row keeps snapshot_a's ID while high-water advances to C.
      Dir.mktmpdir("ewh-p314-mono-c") do |dir_c|
        snapshot_c = import_snapshot!([
          bundle_record("worker", aire_worker(11, first_name: "Ana", last_name: "Cruz", email: "ana@harborfinch.test")),
          bundle_record("payroll_batch", aire_payroll_batch(101)),
          bundle_record("payroll_settlement_case", open_case_payload)
        ], snapshot_key: "aire-mono-c", dir: dir_c, overrides: { "exported_at" => "2026-12-09T09:00:00Z" })

        run_c = converter.convert!(company: company, snapshot_id: snapshot_c, authorize: ->(_locked) { admin })
        expect(run_c[:status]).to eq("completed")
        expect(run_c[:outcomes]).to eq(created: 0, preserved: 2, updated: 0)
        expect(obl.reload.external_workforce_snapshot_id).to eq(snapshot_a)

        # Snapshot B (T2, between A and C) must NOT apply its older state to the existing obligation.
        Dir.mktmpdir("ewh-p314-mono-b") do |dir_b|
          snapshot_b = import_snapshot!([
            bundle_record("worker", aire_worker(11, first_name: "Ana", last_name: "Cruz", email: "ana@harborfinch.test")),
            bundle_record("payroll_batch", aire_payroll_batch(101)),
            bundle_record("payroll_settlement_case", open_case_payload.merge("status" => "settled"))
          ], snapshot_key: "aire-mono-b", dir: dir_b, overrides: { "exported_at" => "2026-12-08T09:00:00Z" })

          preview_b = converter.preview(company: company, snapshot_id: snapshot_b)
          expect(preview_b[:stale_snapshot_ignored]).to be >= 1
          expect(preview_b[:outcomes][:updated]).to eq(0)

          run_b = converter.convert!(company: company, snapshot_id: snapshot_b, authorize: ->(_locked) { admin })
          expect(run_b[:status]).to eq("completed")
          expect(run_b[:stale_snapshot_ignored]).to be >= 1
          expect(run_b[:outcomes][:updated]).to eq(0)

          expect(obl.reload).to have_attributes(
            obligation_status: "open",
            checksum_status: "verified",
            external_workforce_snapshot_id: snapshot_a
          )
        end
      end
    end
  end

  it "includes overlapping pay_period_id-less pending attestations and open statement requests in employee_period_evidence when queried by pay_period_id while excluding non-overlapping periods and other employees" do
    coworker = create(:employee, company: company, first_name: "Ben", last_name: "Santos", email: "ben@harborfinch.test")
    other_company = aire_demo_company(name: "Other Scope Co", organization: organization)
    other_company_period = TenantScope.with_company(other_company.id) do
      create(:pay_period, company: other_company, start_date: pay_period.start_date, end_date: pay_period.end_date,
        pay_date: pay_period.pay_date, status: "draft")
    end
    snapshot_id = import_snapshot!([
      bundle_record("worker", aire_worker(11, first_name: "Ana", last_name: "Cruz", email: "ana@harborfinch.test", uuid: ana_uuid)),
      bundle_record("worker", aire_worker(22, first_name: "Ben", last_name: "Santos", email: "ben@harborfinch.test")),
      bundle_record("payroll_calendar_period", aire_calendar_period(2, external_pay_period_id: next_pay_period.id, payroll_batch_id: 102)),
      bundle_record("payroll_batch", aire_payroll_batch(102, public_id: "batch_nov_2", start_date: "2026-11-16", end_date: "2026-11-30")),
      # Ana's obligations inside pay_period (2026-11-01..2026-11-15) with pay_period_id: nil
      bundle_record("payroll_payment_attestation", aire_payment_attestation(701, user_id: 11, status: "pending_evidence", work_date: "2026-11-06", hours: "3.50")),
      bundle_record("pay_document_request", aire_pay_document_request(803, user_id: 11, status: "open", document_date: "2026-11-10")),
      # Date-only issued manual allocation receipt (pay_period_id: nil) overlapping pay_period
      bundle_record("payroll_manual_allocation", aire_manual_allocation(901, user_id: 11, time_entry_id: 507, status: "issued", work_date: "2026-11-07", pay_date: "2026-11-20", issued_at: "2026-11-20T12:00:00Z", payment_reference: "CHK-901")),
      # Ana's obligations & receipt inside next_pay_period (2026-11-16..2026-11-30)
      bundle_record("payroll_payment_attestation", aire_payment_attestation(702, user_id: 11, time_entry_id: 504, status: "pending_evidence", work_date: "2026-11-22", hours: "2.00")),
      bundle_record("pay_document_request", aire_pay_document_request(804, user_id: 11, status: "open", document_date: "2026-11-25")),
      bundle_record("payroll_manual_allocation", aire_manual_allocation(902, user_id: 11, time_entry_id: 508, status: "issued", work_date: "2026-11-22", pay_date: "2026-12-05", issued_at: "2026-12-05T12:00:00Z", payment_reference: "CHK-902")),
      bundle_record("payroll_settlement_case", aire_settlement_case(602, origin_payroll_batch_id: 102, source_user_id: 11, source_time_entry_id: 505, status: "open", original_work_date: "2026-11-06")),
      # Coworker Ben's obligation in the same pay_period (must never bleed into Ana's evidence)
      bundle_record("payroll_payment_attestation", aire_payment_attestation(703, user_id: 22, time_entry_id: 506, status: "pending_evidence", work_date: "2026-11-06", hours: "4.00"))
    ], snapshot_key: "aire-period-overlap-obligations")
    map_worker!(11, ana)
    map_worker!(22, coworker)

    TenantScope.with_company(company.id) do
      converter.convert!(company: company, snapshot_id: snapshot_id, authorize: ->(_locked) { admin })

      nov1_bundle = evidence.employee_period_evidence(company: company, employee_id: ana.id, pay_period_id: pay_period.id)
      expect(nov1_bundle[:open_obligations].map { |o| o[:source_record_id] }).to contain_exactly(
        "payroll_payment_attestation:701",
        "pay_document_request:803"
      )
      expect(nov1_bundle[:open_obligations]).to all(include(pay_period_id: nil, payment_authority: false))
      expect(nov1_bundle[:receipts].map { |r| r[:source_record_id] }).to contain_exactly("payroll_manual_allocation:901")
      expect(nov1_bundle[:receipts].sole).to include(pay_period_id: nil, payment_authority: false)

      nov2_bundle = evidence.employee_period_evidence(company: company, employee_id: ana.id, pay_period_id: next_pay_period.id)
      expect(nov2_bundle[:open_obligations].map { |o| o[:source_record_id] }).to contain_exactly(
        "payroll_payment_attestation:702",
        "pay_document_request:804",
        "payroll_settlement_case:602"
      )
      expect(nov2_bundle[:receipts].map { |r| r[:source_record_id] }).to contain_exactly("payroll_manual_allocation:902")

      # Direct ID-only model scopes (no explicit period_start/period_end) apply the same date fallback safely.
      direct_nov1_obligations = ExternalWorkforcePayrollObligation
        .where(company_id: company.id)
        .for_employee_period(employee_id: ana.id, pay_period_id: pay_period.id)
      expect(direct_nov1_obligations.pluck(:source_record_id)).to contain_exactly(
        "payroll_payment_attestation:701",
        "pay_document_request:803"
      )

      direct_nov2_obligations = ExternalWorkforcePayrollObligation
        .where(company_id: company.id)
        .for_employee_period(employee_id: ana.id, pay_period_id: next_pay_period.id)
      expect(direct_nov2_obligations.pluck(:source_record_id)).to contain_exactly(
        "payroll_payment_attestation:702",
        "pay_document_request:804",
        "payroll_settlement_case:602"
      )

      direct_nov1_records = ExternalWorkforceStatementRecord
        .where(company_id: company.id)
        .for_employee_period(employee_id: ana.id, pay_period_id: pay_period.id)
      expect(direct_nov1_records.pluck(:source_record_id)).to contain_exactly("payroll_manual_allocation:901")

      direct_nov2_records = ExternalWorkforceStatementRecord
        .where(company_id: company.id)
        .for_employee_period(employee_id: ana.id, pay_period_id: next_pay_period.id)
      expect(direct_nov2_records.pluck(:source_record_id)).to contain_exactly("payroll_manual_allocation:902")

      # A cross-company pay_period_id must never match via date fallback even with identical dates.
      expect(
        ExternalWorkforcePayrollObligation
          .where(company_id: company.id)
          .for_employee_period(employee_id: ana.id, pay_period_id: other_company_period.id)
      ).to be_empty
      expect(
        ExternalWorkforceStatementRecord
          .where(company_id: company.id)
          .for_employee_period(employee_id: ana.id, pay_period_id: other_company_period.id)
      ).to be_empty
    end
  end

  it "closes previously open obligations when AIRE fulfills a request, issues a manual allocation, or resolves an attestation" do
    snapshot_v1 = import_snapshot!([
      bundle_record("worker", aire_worker(11, first_name: "Ana", last_name: "Cruz", uuid: ana_uuid)),
      bundle_record("pay_document_request", aire_pay_document_request(803, user_id: 11, status: "open")),
      bundle_record("payroll_manual_allocation", aire_manual_allocation(901, user_id: 11, status: "committed", payment_cancelled_at: "2026-11-19T08:00:00Z")),
      bundle_record("payroll_payment_attestation", aire_payment_attestation(701, user_id: 11, status: "pending_evidence", hours: "3.50", source_user_uuid: ana_uuid))
    ], snapshot_key: "aire-close-v1", overrides: { "exported_at" => "2026-12-07T09:00:00Z" })
    map_worker!(11, ana)

    TenantScope.with_company(company.id) do
      converter.convert!(company: company, snapshot_id: snapshot_v1, authorize: ->(_locked) { admin })
      expect(ExternalWorkforcePayrollObligation.open_obligations.count).to eq(3)

      # NIT 8: payment_cancelled_at is preserved on committed manual allocation obligation
      alloc_obl = ExternalWorkforcePayrollObligation.find_by!(source_record_id: "payroll_manual_allocation:901")
      expect(alloc_obl.evidence_summary["payment_cancelled_at"]).to eq("2026-11-19T08:00:00Z")

      Dir.mktmpdir("ewh-p314-close-v2") do |dir_v2|
        snapshot_v2 = import_snapshot!([
          bundle_record("worker", aire_worker(11, first_name: "Ana", last_name: "Cruz", uuid: ana_uuid)),
          bundle_record("pay_document_request", aire_pay_document_request(803, user_id: 11, status: "fulfilled").merge("resolved_at" => "2026-11-22T10:00:00Z")),
          bundle_record("payroll_manual_allocation", aire_manual_allocation(901, user_id: 11, status: "issued", issued_at: "2026-11-22T10:00:00Z", payment_reference: "CHK-5001", payment_cancelled_at: "2026-11-19T08:00:00Z")),
          bundle_record("payroll_payment_attestation", aire_payment_attestation(701, user_id: 11, status: "resolved", hours: "3.50", source_user_uuid: ana_uuid, resolved_at: "2026-11-22T10:00:00Z", resolution_evidence: { "payroll_payment_event_id" => "evt_att_701" }))
        ], snapshot_key: "aire-close-v2", dir: dir_v2, overrides: { "exported_at" => "2026-12-08T09:00:00Z" })

        run_v2 = converter.convert!(company: company, snapshot_id: snapshot_v2, authorize: ->(_locked) { admin })
        expect(run_v2[:status]).to eq("completed")
        expect(run_v2[:counts][:open_obligations]).to eq(0)
        expect(ExternalWorkforcePayrollObligation.open_obligations.count).to eq(0)

        %w[
          pay_document_request:803
          payroll_manual_allocation:901
          payroll_payment_attestation:701
        ].each do |source_record_id|
          obl = ExternalWorkforcePayrollObligation.find_by!(source_record_id: source_record_id)
          expect(obl.obligation_status).to eq("settled")
          expect(obl.checksum_status).to eq("verified")
        end

        # Closed statement/receipt records exist and NIT 8 preserves payment_cancelled_at on the receipt too
        alloc_receipt = ExternalWorkforceStatementRecord.find_by!(record_kind: "payroll_receipt", source_record_id: "payroll_manual_allocation:901")
        expect(alloc_receipt.summary_evidence["payment_cancelled_at"]).to eq("2026-11-19T08:00:00Z")

        # Replaying v1 never re-opens closed obligations
        converter.convert!(company: company, snapshot_id: snapshot_v1, authorize: ->(_locked) { admin })
        expect(ExternalWorkforcePayrollObligation.open_obligations.count).to eq(0)
      end
    end
  end

  it "never creates new open obligations when converting an older snapshot after a newer snapshot already closed those records" do
    snapshot_newer = import_snapshot!([
      bundle_record("worker", aire_worker(11, first_name: "Ana", last_name: "Cruz", uuid: ana_uuid)),
      bundle_record("pay_document_request", aire_pay_document_request(803, user_id: 11, status: "fulfilled").merge("resolved_at" => "2026-11-22T10:00:00Z")),
      bundle_record("payroll_manual_allocation", aire_manual_allocation(901, user_id: 11, status: "issued", issued_at: "2026-11-22T10:00:00Z", payment_reference: "CHK-5001")),
      bundle_record("payroll_payment_attestation", aire_payment_attestation(701, user_id: 11, status: "resolved", hours: "3.50", source_user_uuid: ana_uuid, resolved_at: "2026-11-22T10:00:00Z", resolution_evidence: { "payroll_payment_event_id" => "evt_att_701" }))
    ], snapshot_key: "aire-newer-first-v2", overrides: { "exported_at" => "2026-12-08T09:00:00Z" })
    map_worker!(11, ana)

    TenantScope.with_company(company.id) do
      newer_run = converter.convert!(company: company, snapshot_id: snapshot_newer, authorize: ->(_locked) { admin })
      expect(newer_run[:status]).to eq("completed")
      expect(newer_run[:counts][:open_obligations]).to eq(0)
      expect(ExternalWorkforcePayrollObligation.count).to eq(0)
      expect(ExternalWorkforcePayrollObligation.open_obligations.count).to eq(0)
      expect(ExternalWorkforceStatementRecord.count).to eq(3)

      Dir.mktmpdir("ewh-p314-older-after-newer") do |dir_older|
        snapshot_older = import_snapshot!([
          bundle_record("worker", aire_worker(11, first_name: "Ana", last_name: "Cruz", uuid: ana_uuid)),
          bundle_record("payroll_batch", aire_payroll_batch(101)),
          bundle_record("pay_document_request", aire_pay_document_request(803, user_id: 11, status: "open")),
          bundle_record("payroll_manual_allocation", aire_manual_allocation(901, user_id: 11, status: "committed")),
          bundle_record("payroll_payment_attestation", aire_payment_attestation(701, user_id: 11, status: "pending_evidence", hours: "3.50", source_user_uuid: ana_uuid)),
          # Phantom older-only settlement case not present in the newer snapshot (exercises company+source high-water mark)
          bundle_record("payroll_settlement_case", aire_settlement_case(602, origin_payroll_batch_id: 101, source_user_id: 11, status: "open"))
        ], snapshot_key: "aire-older-second-v1", dir: dir_older, overrides: { "exported_at" => "2026-12-07T09:00:00Z" })

        older_preview = converter.preview(company: company, snapshot_id: snapshot_older)
        expect(older_preview[:counts][:open_obligations]).to eq(0)
        expect(older_preview[:counts][:obligations]).to eq(0)
        expect(older_preview[:stale_snapshot_ignored]).to eq(4)

        older_run = converter.convert!(company: company, snapshot_id: snapshot_older, authorize: ->(_locked) { admin })
        expect(older_run[:status]).to eq("completed")
        expect(older_run[:counts][:open_obligations]).to eq(0)
        expect(older_run[:counts][:obligations]).to eq(0)
        expect(older_run[:stale_snapshot_ignored]).to eq(4)
        expect(ExternalWorkforcePayrollObligation.count).to eq(0)
        expect(ExternalWorkforcePayrollObligation.open_obligations.count).to eq(0)
        expect(ExternalWorkforceStatementRecord.where(source_record_id: %w[
          pay_document_request:803
          payroll_manual_allocation:901
          payroll_payment_attestation:701
        ]).count).to eq(3)
      end
    end
  end

  it "suppresses excluded_hours_obligation when covered by carryover, manual allocation, or pending attestation, and marks uncovered exclusions pending_review" do
    snapshot_id = import_snapshot!([
      bundle_record("worker", aire_worker(11, first_name: "Ana", last_name: "Cruz")),
      bundle_record("payroll_batch", aire_payroll_batch(101, public_id: "batch_nov_1", start_date: "2026-11-01", end_date: "2026-11-15")),
      bundle_record("payroll_batch", aire_payroll_batch(102, public_id: "batch_nov_2", start_date: "2026-11-16", end_date: "2026-11-30")),
      # Covered by later carryover entry (time_entry 510)
      bundle_record("payroll_batch_exclusion", aire_payroll_batch_exclusion(410, payroll_batch_id: 101, source_user_id: 11, source_time_entry_id: 510, held_total_hours: "4.00")),
      bundle_record("payroll_batch_entry", aire_payroll_batch_entry(210, payroll_batch_id: 102, source_user_id: 11, source_time_entry_id: 510, source_kind: "carryover", total_hours: "4.00", regular_hours: "4.00")),
      # Covered by manual allocation (time_entry 511)
      bundle_record("payroll_batch_exclusion", aire_payroll_batch_exclusion(411, payroll_batch_id: 101, source_user_id: 11, source_time_entry_id: 511, held_total_hours: "3.00")),
      bundle_record("payroll_manual_allocation", aire_manual_allocation(911, user_id: 11, time_entry_id: 511, status: "committed", regular_hours: "3.00")),
      # Covered by pending attestation (time_entry 512)
      bundle_record("payroll_batch_exclusion", aire_payroll_batch_exclusion(412, payroll_batch_id: 101, source_user_id: 11, source_time_entry_id: 512, held_total_hours: "2.50")),
      bundle_record("payroll_payment_attestation", aire_payment_attestation(712, user_id: 11, time_entry_id: 512, status: "pending_evidence", hours: "2.50")),
      # Uncovered exclusion (time_entry 513) -> pending_review, NOT open!
      bundle_record("payroll_batch_exclusion", aire_payroll_batch_exclusion(413, payroll_batch_id: 101, source_user_id: 11, source_time_entry_id: 513, held_total_hours: "5.00"))
    ], snapshot_key: "aire-exclusions-suppression")
    map_worker!(11, ana)

    TenantScope.with_company(company.id) do
      result = converter.convert!(company: company, snapshot_id: snapshot_id, authorize: ->(_locked) { admin })
      expect(result[:status]).to eq("completed")

      excl_obligations = ExternalWorkforcePayrollObligation.where(obligation_kind: "excluded_hours_obligation").to_a
      expect(excl_obligations.map(&:source_record_id)).to eq([ "payroll_batch_exclusion:413" ])

      uncovered = excl_obligations.sole
      expect(uncovered).to have_attributes(
        obligation_status: "pending_review",
        disposition: "pending_review",
        reconciliation_status: "pending_review",
        open_obligation?: false
      )
      expect(ExternalWorkforcePayrollObligation.open_obligations.where(obligation_kind: "excluded_hours_obligation")).to be_empty
    end
  end

  it "requires valid non-nil batch dates and a strictly later batch for carryover coverage, while allowing explicit same-batch corrections" do
    nil_date_batch = aire_payroll_batch(103, public_id: "batch_nil_dates", start_date: "2026-11-16", end_date: "2026-11-30")
      .merge("start_date" => nil, "end_date" => nil)

    snapshot_id = import_snapshot!([
      bundle_record("worker", aire_worker(11, first_name: "Ana", last_name: "Cruz")),
      bundle_record("payroll_batch", aire_payroll_batch(101, public_id: "batch_nov_1", start_date: "2026-11-01", end_date: "2026-11-15")),
      bundle_record("payroll_batch", aire_payroll_batch(102, public_id: "batch_nov_2", start_date: "2026-11-16", end_date: "2026-11-30")),
      bundle_record("payroll_batch", nil_date_batch),
      # Carryover in the SAME batch (101) -> must NOT suppress exclusion 420
      bundle_record("payroll_batch_exclusion", aire_payroll_batch_exclusion(420, payroll_batch_id: 101, source_user_id: 11, source_time_entry_id: 520, held_total_hours: "2.00")),
      bundle_record("payroll_batch_entry", aire_payroll_batch_entry(220, payroll_batch_id: 101, source_user_id: 11, source_time_entry_id: 520, source_kind: "carryover", total_hours: "2.00", regular_hours: "2.00")),
      # Carryover in a nil-date batch (103) -> must NOT suppress exclusion 421
      bundle_record("payroll_batch_exclusion", aire_payroll_batch_exclusion(421, payroll_batch_id: 101, source_user_id: 11, source_time_entry_id: 521, held_total_hours: "2.50")),
      bundle_record("payroll_batch_entry", aire_payroll_batch_entry(221, payroll_batch_id: 103, source_user_id: 11, source_time_entry_id: 521, source_kind: "carryover", total_hours: "2.50", regular_hours: "2.50")),
      # Exclusion in a nil-date batch (103) -> must NOT be suppressed even if batch 102 has a carryover
      bundle_record("payroll_batch_exclusion", aire_payroll_batch_exclusion(422, payroll_batch_id: 103, source_user_id: 11, source_time_entry_id: 522, held_total_hours: "3.00")),
      bundle_record("payroll_batch_entry", aire_payroll_batch_entry(222, payroll_batch_id: 102, source_user_id: 11, source_time_entry_id: 522, source_kind: "carryover", total_hours: "3.00", regular_hours: "3.00")),
      # Explicit correction in the SAME dated batch (101) -> DOES suppress exclusion 423
      bundle_record("payroll_batch_exclusion", aire_payroll_batch_exclusion(423, payroll_batch_id: 101, source_user_id: 11, source_time_entry_id: 523, held_total_hours: "1.50")),
      bundle_record("payroll_batch_entry", aire_payroll_batch_entry(223, payroll_batch_id: 101, source_user_id: 11, source_time_entry_id: 523, source_kind: "correction", total_hours: "1.50", regular_hours: "1.50")),
      # Carryover in a strictly LATER dated batch (102) -> DOES suppress exclusion 424
      bundle_record("payroll_batch_exclusion", aire_payroll_batch_exclusion(424, payroll_batch_id: 101, source_user_id: 11, source_time_entry_id: 524, held_total_hours: "4.00")),
      bundle_record("payroll_batch_entry", aire_payroll_batch_entry(224, payroll_batch_id: 102, source_user_id: 11, source_time_entry_id: 524, source_kind: "carryover", total_hours: "4.00", regular_hours: "4.00"))
    ], snapshot_key: "aire-carryover-date-guard")
    map_worker!(11, ana)

    TenantScope.with_company(company.id) do
      result = converter.convert!(company: company, snapshot_id: snapshot_id, authorize: ->(_locked) { admin })
      expect(result[:status]).to eq("completed")

      excl_obligations = ExternalWorkforcePayrollObligation.where(obligation_kind: "excluded_hours_obligation").order(:source_record_id).to_a
      expect(excl_obligations.map(&:source_record_id)).to contain_exactly(
        "payroll_batch_exclusion:420",
        "payroll_batch_exclusion:421",
        "payroll_batch_exclusion:422"
      )
      expect(excl_obligations).to all(have_attributes(obligation_status: "pending_review"))
    end
  end

  it "excludes unmapped coworkers' lines from another employee's period evidence, resolves null-user entry events via O(1) lookup, and marks orphan records pending_review" do
    coworker_uuid = SecureRandom.uuid
    batch_payload = aire_payroll_batch(101, public_id: "batch_shared_1", start_date: "2026-11-01", end_date: "2026-11-15")
    snapshot_id = import_snapshot!([
      bundle_record("worker", aire_worker(11, first_name: "Ana", last_name: "Cruz", uuid: ana_uuid)),
      bundle_record("worker", aire_worker(22, first_name: "Ben", last_name: "Unmapped", uuid: coworker_uuid)),
      bundle_record("payroll_calendar_period", aire_calendar_period(1, external_pay_period_id: pay_period.id, payroll_batch_id: 101)),
      bundle_record("payroll_batch", batch_payload),
      # Ana's batch entry + entry event with nil user_id & nil user_uuid (resolved via [batch_id, time_entry_id])
      bundle_record("payroll_batch_entry", aire_payroll_batch_entry(201, payroll_batch_id: 101, source_user_id: 11, source_time_entry_id: 501, source_user_uuid: ana_uuid)),
      bundle_record("payroll_entry_processing_event", aire_entry_processing_event(301, payroll_batch_id: 101, source_time_entry_id: 501, source_user_uuid: nil, external_pay_period_id: pay_period.id)),
      # Unmapped Coworker Ben's batch entry, receipt event, and correction in the same batch/period
      bundle_record("payroll_batch_entry", aire_payroll_batch_entry(202, payroll_batch_id: 101, source_user_id: 22, source_time_entry_id: 502, source_user_uuid: coworker_uuid)),
      bundle_record("payroll_entry_processing_event", aire_entry_processing_event(302, payroll_batch_id: 101, source_time_entry_id: 502, source_user_uuid: coworker_uuid, external_pay_period_id: pay_period.id)),
      bundle_record("payroll_obligation_correction", aire_obligation_correction(502, payroll_batch_entry_id: 202, successor_pay_period_id: pay_period.id, batch_checksum: batch_payload["checksum"])),
      # Orphan records (NIT 7): pay_document_item without delivery, payroll_batch_entry without batch
      bundle_record("pay_document_item", aire_pay_document_item(899, pay_document_delivery_id: 9999, reference: "orphan-stmt")),
      bundle_record("payroll_batch_entry", aire_payroll_batch_entry(299, payroll_batch_id: 9999, source_user_id: 11, source_time_entry_id: 599))
    ], snapshot_key: "aire-isolation-orphans")
    map_worker!(11, ana)

    TenantScope.with_company(company.id) do
      converter.convert!(company: company, snapshot_id: snapshot_id, authorize: ->(_locked) { admin })

      # SHOULD-FIX 6: Null-user entry event resolved to Ana via O(1) index
      ana_receipt = ExternalWorkforceStatementRecord.find_by!(source_record_id: "payroll_entry_processing_event:301")
      expect(ana_receipt).to have_attributes(source_worker_id: "11", employee_id: ana.id, disposition: "converted")

      # SHOULD-FIX 5: Ana's period evidence contains ZERO of unmapped coworker Ben's lines
      bundle = evidence.employee_period_evidence(company: company, employee_id: ana.id, pay_period_id: pay_period.id)
      returned_source_ids = (bundle[:batches] + bundle[:receipts] + bundle[:late_corrections]).map { |r| r[:source_record_id] }
      expect(returned_source_ids).to include("payroll_batch:101", "payroll_batch_entry:201", "payroll_entry_processing_event:301")
      expect(returned_source_ids).not_to include(
        "payroll_batch_entry:202",
        "payroll_entry_processing_event:302",
        "payroll_obligation_correction:502"
      )

      # NIT 7: Orphans are pending_review instead of converted/reconciled
      orphan_item = ExternalWorkforceStatementRecord.find_by!(source_record_id: "pay_document_item:899")
      expect(orphan_item).to have_attributes(
        disposition: "pending_review",
        reconciliation_status: "pending_review",
        disposition_reason: "missing_parent_pay_document_delivery"
      )
      orphan_entry = ExternalWorkforceStatementRecord.find_by!(source_record_id: "payroll_batch_entry:299")
      expect(orphan_entry).to have_attributes(
        disposition: "pending_review",
        reconciliation_status: "pending_review",
        disposition_reason: "missing_parent_payroll_batch"
      )
    end
  end

  it "recomputes correction request_digest, requires actual digest verification on empty/missing batch payloads, and refuses to let a checksum-mismatched carryover batch suppress or supersede held-hours exclusions" do
    valid_batch = aire_payroll_batch(101, public_id: "batch_nov_1", start_date: "2026-11-01", end_date: "2026-11-15")
    empty_hash = ExternalWorkforceHistory::Contract.sha256("{}")
    import_backed_sha = "c" * 64
    tampered_digest = "d" * 64

    fake_import = instance_double(
      TimeTrackingImport,
      external_batch_id: "batch_empty_import_backed",
      external_batch_checksum: import_backed_sha
    )
    import_chain = double("TimeTrackingImportChain")
    allow(TimeTrackingImport).to receive(:where).with(company_id: company.id).and_return(import_chain)
    allow(import_chain).to receive_message_chain(:where, :not, :select, :index_by).and_return(
      "batch_empty_import_backed" => fake_import
    )

    snapshot_v1 = import_snapshot!([
      bundle_record("worker", aire_worker(11, first_name: "Ana", last_name: "Cruz")),
      bundle_record("payroll_batch", valid_batch),
      bundle_record("payroll_batch_entry", aire_payroll_batch_entry(201, payroll_batch_id: 101, source_user_id: 11, source_time_entry_id: 501)),
      # Correction with a well-formed 64-hex request_digest that does NOT match command's canonical SHA-256
      bundle_record("payroll_obligation_correction", aire_obligation_correction(
        501,
        payroll_batch_entry_id: 201,
        successor_pay_period_id: pay_period.id,
        batch_checksum: valid_batch["checksum"],
        request_digest: tampered_digest
      )),
      # Empty payload {} with non-matching checksum and no local import -> MUST fail closed as mismatch
      bundle_record("payroll_batch", aire_payroll_batch(102, public_id: "batch_empty_unverified", inner_payload: {}, checksum: "e" * 64)),
      # Missing payload (nil) with checksum and no local import -> MUST fail closed as mismatch
      bundle_record("payroll_batch", aire_payroll_batch(103, public_id: "batch_nil_unverified", checksum: "f" * 64).except("payload")),
      # Empty payload {} with checksum == sha256("{}") -> verified
      bundle_record("payroll_batch", aire_payroll_batch(104, public_id: "batch_empty_exact", inner_payload: {}, checksum: empty_hash)),
      # Empty payload {} backed by a matching local TimeTrackingImport checksum -> verified
      bundle_record("payroll_batch", aire_payroll_batch(105, public_id: "batch_empty_import_backed", inner_payload: {}, checksum: import_backed_sha)),
      # Held-hours exclusion in batch 101 whose ONLY carryover is in checksum-mismatched later batch 106 -> must stay pending_review
      bundle_record("payroll_batch", aire_payroll_batch(106, public_id: "batch_mismatched_carryover", start_date: "2026-11-16", end_date: "2026-11-30", checksum: "9" * 64)),
      bundle_record("payroll_batch_exclusion", aire_payroll_batch_exclusion(430, payroll_batch_id: 101, source_user_id: 11, source_time_entry_id: 530, held_total_hours: "4.00")),
      bundle_record("payroll_batch_entry", aire_payroll_batch_entry(230, payroll_batch_id: 106, source_user_id: 11, source_time_entry_id: 530, source_kind: "carryover", total_hours: "4.00", regular_hours: "4.00")),
      # Blank/missing declared batch checksums MUST fail closed and NEVER suppress held-hours exclusions
      bundle_record("payroll_batch", aire_payroll_batch(108, public_id: "batch_blank_checksum", start_date: "2026-11-16", end_date: "2026-11-30").merge("checksum" => "")),
      bundle_record("payroll_batch", aire_payroll_batch(109, public_id: "batch_missing_checksum", start_date: "2026-11-16", end_date: "2026-11-30").except("checksum")),
      bundle_record("payroll_batch_exclusion", aire_payroll_batch_exclusion(432, payroll_batch_id: 101, source_user_id: 11, source_time_entry_id: 532, held_total_hours: "3.00")),
      bundle_record("payroll_batch_entry", aire_payroll_batch_entry(232, payroll_batch_id: 108, source_user_id: 11, source_time_entry_id: 532, source_kind: "carryover", total_hours: "3.00", regular_hours: "3.00")),
      # Uncovered exclusion 431 to test that a later snapshot's mismatched carryover batch cannot supersede it
      bundle_record("payroll_batch_exclusion", aire_payroll_batch_exclusion(431, payroll_batch_id: 101, source_user_id: 11, source_time_entry_id: 531, held_total_hours: "2.50"))
    ], snapshot_key: "aire-digest-and-carryover-guards-v1", overrides: { "exported_at" => "2026-12-07T09:00:00Z" })
    map_worker!(11, ana)

    TenantScope.with_company(company.id) do
      run_v1 = converter.convert!(company: company, snapshot_id: snapshot_v1, authorize: ->(_locked) { admin })
      expect(run_v1[:status]).to eq("completed_with_mismatches")

      # 1. Tampered request_digest is flagged while preserving declared digest
      corr = ExternalWorkforceStatementRecord.find_by!(source_record_id: "payroll_obligation_correction:501")
      expect(corr).to have_attributes(
        checksum_status: "mismatch",
        disposition: "checksum_mismatch",
        reconciliation_status: "checksum_mismatch",
        source_embedded_checksum: tampered_digest
      )
      expect(corr.summary_evidence["request_digest"]).to eq(tampered_digest)
      expect(corr.summary_evidence["checksum_mismatch_reasons"]).to include("correction_request_digest_mismatch")

      # 2. Empty/missing batch payloads require actual digest verification
      empty_unverified = ExternalWorkforceStatementRecord.find_by!(source_record_id: "payroll_batch:102")
      expect(empty_unverified).to have_attributes(checksum_status: "mismatch", disposition: "checksum_mismatch")
      expect(empty_unverified.summary_evidence["checksum_mismatch_reasons"]).to include("batch_payload_checksum_mismatch")

      nil_unverified = ExternalWorkforceStatementRecord.find_by!(source_record_id: "payroll_batch:103")
      expect(nil_unverified).to have_attributes(checksum_status: "mismatch", disposition: "checksum_mismatch")
      expect(nil_unverified.summary_evidence["checksum_mismatch_reasons"]).to include("batch_payload_checksum_mismatch")

      empty_exact = ExternalWorkforceStatementRecord.find_by!(source_record_id: "payroll_batch:104")
      expect(empty_exact).to have_attributes(checksum_status: "verified", disposition: "converted")
      expect(empty_exact.summary_evidence["batch_checksum_verification"]).to eq("verified_canonical_json")

      empty_import_backed = ExternalWorkforceStatementRecord.find_by!(source_record_id: "payroll_batch:105")
      expect(empty_import_backed).to have_attributes(checksum_status: "verified", disposition: "converted")
      expect(empty_import_backed.summary_evidence["batch_checksum_verification"]).to eq("verified_via_cornerstone_import")

      # 3. Mismatched and blank/missing-checksum carryover batches must NOT suppress exclusions
      blank_checksum_batch = ExternalWorkforceStatementRecord.find_by!(source_record_id: "payroll_batch:108")
      expect(blank_checksum_batch).to have_attributes(checksum_status: "mismatch", disposition: "checksum_mismatch")
      expect(blank_checksum_batch.summary_evidence["checksum_mismatch_reasons"]).to include("batch_checksum_missing")

      missing_checksum_batch = ExternalWorkforceStatementRecord.find_by!(source_record_id: "payroll_batch:109")
      expect(missing_checksum_batch).to have_attributes(checksum_status: "mismatch", disposition: "checksum_mismatch")
      expect(missing_checksum_batch.summary_evidence["checksum_mismatch_reasons"]).to include("batch_checksum_missing")

      excl_430 = ExternalWorkforcePayrollObligation.find_by!(source_record_id: "payroll_batch_exclusion:430")
      expect(excl_430).to have_attributes(obligation_status: "pending_review", disposition: "pending_review")

      excl_432 = ExternalWorkforcePayrollObligation.find_by!(source_record_id: "payroll_batch_exclusion:432")
      expect(excl_432).to have_attributes(obligation_status: "pending_review", disposition: "pending_review")

      excl_431 = ExternalWorkforcePayrollObligation.find_by!(source_record_id: "payroll_batch_exclusion:431")
      expect(excl_431).to have_attributes(obligation_status: "pending_review", disposition: "pending_review")

      # 4. Newer snapshot adding a carryover in a checksum-mismatched batch must NOT supersede existing exclusion 431
      Dir.mktmpdir("ewh-p314-mismatched-supersede-v2") do |dir_v2|
        snapshot_v2 = import_snapshot!([
          bundle_record("worker", aire_worker(11, first_name: "Ana", last_name: "Cruz")),
          bundle_record("payroll_batch", valid_batch),
          bundle_record("payroll_batch", aire_payroll_batch(107, public_id: "batch_mismatched_carryover_v2", start_date: "2026-11-16", end_date: "2026-11-30", checksum: "8" * 64)),
          bundle_record("payroll_batch_exclusion", aire_payroll_batch_exclusion(431, payroll_batch_id: 101, source_user_id: 11, source_time_entry_id: 531, held_total_hours: "2.50")),
          bundle_record("payroll_batch_entry", aire_payroll_batch_entry(231, payroll_batch_id: 107, source_user_id: 11, source_time_entry_id: 531, source_kind: "carryover", total_hours: "2.50", regular_hours: "2.50"))
        ], snapshot_key: "aire-digest-and-carryover-guards-v2", dir: dir_v2, overrides: { "exported_at" => "2026-12-08T09:00:00Z" })

        converter.convert!(company: company, snapshot_id: snapshot_v2, authorize: ->(_locked) { admin })
        expect(excl_431.reload).to have_attributes(obligation_status: "pending_review", disposition: "pending_review")
      end
    end
  end

  it "enforces Gate.enabled? in the rake task preview mode" do
    Rails.application.load_tasks unless Rake::Task.task_defined?("workforce_history:convert_statements_obligations")
    snapshot_id = import_snapshot!([
      bundle_record("worker", aire_worker(11, first_name: "Ana", last_name: "Cruz")),
      bundle_record("payroll_batch", aire_payroll_batch(101))
    ], snapshot_key: "aire-rake-gate")

    saved_env = %w[COMPANY_ID EXPECTED_COMPANY_NAME SOURCE_SYSTEM SNAPSHOT_KEY APPLY].to_h { |k| [ k, ENV[k] ] }
    begin
      ENV["COMPANY_ID"] = company.id.to_s
      ENV["EXPECTED_COMPANY_NAME"] = company.name
      ENV["SOURCE_SYSTEM"] = "aire"
      ENV["SNAPSHOT_KEY"] = "aire-rake-gate"
      ENV.delete("APPLY")
      task = Rake::Task["workforce_history:convert_statements_obligations"]

      # With phone clock ON, preview runs cleanly without creating an import row.
      task.reenable
      expect { task.invoke }.to output(/"apply": false.*DRY RUN ONLY/m).to_stdout
      expect(TenantScope.with_company(company.id) { ExternalWorkforceStatementImport.where(external_workforce_snapshot_id: snapshot_id).count }).to eq(0)

      # With phone clock OFF, the gate aborts with the gate-specific stderr message and creates no import.
      latest = TenantScope.with_company(company.id) do
        CompanyModuleSwitch.open.find_by!(company: company, key: Timekeeping::PhoneClock::SWITCH_KEY)
      end
      TenantScope.with_company(company.id) do
        ModuleSwitch.turn_off!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: admin, expected_id: latest.id, reason: "Test gate")
      end

      task.reenable
      expect do
        expect { task.invoke }.to raise_error(SystemExit)
      end.to output(/FAILED: the phone clock is not on for this company\./).to_stderr
      expect(TenantScope.with_company(company.id) { ExternalWorkforceStatementImport.where(external_workforce_snapshot_id: snapshot_id).count }).to eq(0)
    ensure
      saved_env.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
    end
  end
end

RSpec.describe "ExternalWorkforceHistory::StatementObligationConverter concurrency", :postgres_concurrency do
  include ExternalWorkforceHistoryHelpers

  self.use_transactional_tests = false

  before do
    @bundle_dir = Dir.mktmpdir("ewh-p314-concurrency")
    @organization = create(:organization, slug: "ewh-race-#{SecureRandom.hex(4)}")
    @company = aire_demo_company(name: "Race Demo Co", organization: @organization)
    @admin = create(:user, role: :org_admin, organization: @organization, company: @company)
    @department = create(:department, company: @company)
    @ana = create(:employee, company: @company, department: @department, first_name: "Ana", last_name: "Cruz", email: "ana.race@harborfinch.test")
    enable_phone_clock_for!(@company, @admin)

    write_bundle(@bundle_dir, records: [
      bundle_record("worker", aire_worker(11, first_name: "Ana", last_name: "Cruz", email: "ana.race@harborfinch.test")),
      bundle_record("payroll_batch", aire_payroll_batch(101)),
      bundle_record("payroll_batch_entry", aire_payroll_batch_entry(201, payroll_batch_id: 101, source_user_id: 11)),
      bundle_record("payroll_settlement_case", aire_settlement_case(601, origin_payroll_batch_id: 101, source_user_id: 11))
    ], snapshot_key: "aire-race-#{SecureRandom.hex(3)}", chunk_size: 10)

    TenantScope.with_company(@company.id) do
      @snapshot_id = ExternalWorkforceHistory::SnapshotImporter.new.import!(
        company: @company,
        reader: ExternalWorkforceHistory::BundleReader.new(@bundle_dir),
        authorize: ->(_locked) { @admin }
      ).fetch(:snapshot_id)
      mapping = ExternalWorkforceIdentityMapping.find_by!(company_id: @company.id, source_worker_id: "11")
      ExternalWorkforceHistory::IdentityMapper.new.record_disposition!(
        company: @company,
        mapping_id: mapping.id,
        disposition: "matched",
        employee_id: @ana.id,
        reason: "Concurrency test match",
        lock_version: mapping.lock_version,
        authorize: ->(_locked) { @admin }
      )
    end
  end

  after do
    FileUtils.remove_entry(@bundle_dir) if @bundle_dir && Dir.exist?(@bundle_dir)
    if @company
      ApplicationRecord.transaction do
        ApplicationRecord.connection.execute("SET LOCAL session_replication_role = 'replica'")
        ExternalWorkforceStatementImport.where(company_id: @company.id).delete_all
        ExternalWorkforceStatementRecord.where(company_id: @company.id).delete_all
        ExternalWorkforcePayrollObligation.where(company_id: @company.id).delete_all
        ExternalWorkforceIdentityMapping.where(company_id: @company.id).delete_all
        ExternalWorkforceSnapshotRecord.where(company_id: @company.id).delete_all
        ExternalWorkforceSnapshot.where(company_id: @company.id).delete_all
        AuditLog.where(company_id: @company.id).delete_all
        CompanyModuleSwitch.where(company_id: @company.id).delete_all
        Employee.where(company_id: @company.id).delete_all
        Department.where(company_id: @company.id).delete_all
        User.where(id: @admin.id).delete_all
        Organization.where(id: @organization.id).update_all(primary_company_id: nil)
        FinanceBook.where(organization_id: @organization.id).delete_all
        Company.where(id: @company.id).delete_all
        Organization.where(id: @organization.id).delete_all
      end
    end
  end

  it "serializes two concurrent conversion threads via company advisory lock with zero duplicates and clean run receipts" do
    ready = Queue.new
    go = Queue.new

    threads = 2.times.map do
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          ready << true
          Timeout.timeout(10) { go.pop }
          TenantScope.with_company(@company.id) do
            ExternalWorkforceHistory::StatementObligationConverter.new.convert!(
              company: @company,
              snapshot_id: @snapshot_id,
              authorize: ->(_locked) { @admin }
            )
          end
        end
      end
    end

    2.times { Timeout.timeout(10) { ready.pop } }
    2.times { go << true }
    results = threads.map { |t| Timeout.timeout(20) { t.value } }

    expect(results.map { |r| r[:status] }).to eq(%w[completed completed])
    expect(results.map { |r| r[:outcomes] }).to contain_exactly(
      { created: 3, preserved: 0, updated: 0 },
      { created: 0, preserved: 3, updated: 0 }
    )

    TenantScope.with_company(@company.id) do
      expect(ExternalWorkforceStatementRecord.where(company_id: @company.id).count).to eq(2)
      expect(ExternalWorkforcePayrollObligation.where(company_id: @company.id).count).to eq(1)
      expect(ExternalWorkforceStatementImport.where(company_id: @company.id).count).to eq(2)
    end
  end
end
