# frozen_string_literal: true

require "rails_helper"

# p5.01 (#897): the restore fails closed on an unresolved checksum conflict,
# accepts a statement a later snapshot legitimately updated (checking both its
# original and its latest provenance), recomputes Payroll's import receipts
# and reconciles their acknowledgements, and requires a finished conversion
# to still reconcile with the native records it wrote.
RSpec.describe "Retained workforce evidence restore integrity (p5.01)" do
  include WorkforceEvidenceHelpers

  let(:organization) { create(:organization) }
  let(:owner) { create(:user, role: :org_admin, organization: organization, company: company, clerk_id: "user_p501i_owner") }
  let!(:ana) { create(:employee, company: company, first_name: "Ana", last_name: "Cruz", email: "ana@harborfinch.test") }
  let!(:pay_period) do
    create(:pay_period, company: company, start_date: Date.new(2026, 11, 1), end_date: Date.new(2026, 11, 15),
      pay_date: Date.new(2026, 11, 20), status: "draft")
  end
  let(:restorer) { Timekeeping::Retirement::WorkforceEvidenceRestorer.new(company: company) }

  def in_company(&)
    TenantScope.with_company(company.id, &)
  end

  # Writes past the evidence tables' own guards, as a tamper would.
  def tamper!(&)
    in_company do
      ActiveRecord::Base.transaction do
        ActiveRecord::Base.connection.execute("SET LOCAL session_replication_role = replica")
        yield
      end
    end
  end

  context "with converted statements" do
    let(:company) { aire_demo_company(name: "Restore Integrity Demo", organization: organization) }
    let!(:snapshot) { retained_workforce_evidence!(company: company, owner: owner, employee: ana, pay_period: pay_period) }

    it "is never intact while a converted statement carries an unresolved checksum conflict (P1-3)" do
      statement = in_company { ExternalWorkforceStatementRecord.where(company_id: company.id, record_kind: "original_statement").sole }
      tamper! do
        statement.update_columns(checksum_status: "mismatch", disposition: "checksum_mismatch", reconciliation_status: "checksum_mismatch")
      end

      report = restorer.restore(snapshot_id: snapshot.id)
      expect(report).to include("intact" => false)
      expect(report["failed_sections"]).to include("statements")
      expect(report.dig("sections", "statements", "failures")).to include("id" => statement.id, "problem" => "unresolved_checksum_mismatch")
    end

    it "is not intact when the completion audit entry no longer records the verified inventory" do
      expect(restorer.restore(snapshot_id: snapshot.id).dig("sections", "audit_links", "snapshot_audit_recorded")).to be(true)
      tamper! do
        AuditLog.where(company_id: company.id, record_type: "ExternalWorkforceSnapshot", record_id: snapshot.id,
          action: "external_workforce_history#snapshot_completed").update_all("metadata = jsonb_set(metadata, '{record_total}', '9')")
      end
      report = restorer.restore(snapshot_id: snapshot.id)
      expect(report.dig("sections", "audit_links")).to include("snapshot_audit_recorded" => false, "intact" => false)
    end

    it "fails closed, without raising, on a completion record count that is not strictly a whole number" do
      total = in_company { ExternalWorkforceSnapshotRecord.where(snapshot_id: snapshot.id).count }
      [ "\"#{total}junk\"", "{}", "[]", "true", "null", "#{total}.5" ].each do |json|
        tamper! do
          AuditLog.where(company_id: company.id, record_type: "ExternalWorkforceSnapshot", record_id: snapshot.id,
            action: "external_workforce_history#snapshot_completed")
            .update_all([ "metadata = jsonb_set(metadata, '{record_total}', ?::jsonb)", json ])
        end
        report = restorer.restore(snapshot_id: snapshot.id)
        expect(report.dig("sections", "audit_links")).to include("snapshot_audit_recorded" => false, "intact" => false), json
      end
      tamper! do
        AuditLog.where(company_id: company.id, record_type: "ExternalWorkforceSnapshot", record_id: snapshot.id,
          action: "external_workforce_history#snapshot_completed")
          .update_all([ "metadata = jsonb_set(metadata, '{record_total}', ?::jsonb)", "\"#{total}\"" ])
      end
      expect(restorer.restore(snapshot_id: snapshot.id).dig("sections", "audit_links", "snapshot_audit_recorded")).to be(true)
    end

    it "restores both snapshots after a later one legitimately updates a statement, and checks both lines of provenance (P1-3)" do
      converter = ExternalWorkforceHistory::StatementObligationConverter.new
      original = in_company { ExternalWorkforceStatementRecord.find_by!(source_record_id: "pay_document_item:802") }
      later = Dir.mktmpdir("p501-lifecycle") do |_dir|
        import_history!(company, owner, [
          bundle_record("worker", aire_worker(11, first_name: "Ana", last_name: "Cruz", email: "ana@harborfinch.test")),
          bundle_record("pay_document_delivery", aire_pay_document_delivery(801, user_id: 11)),
          bundle_record("pay_document_item", aire_pay_document_item(802, pay_document_delivery_id: 801, reference: "stmt-ret-001", download_count: 3)
            .merge("updated_at" => "2026-11-25T12:00:00Z"))
        ], key: "aire-retained-2026-12-08", exported_at: "2026-12-08T09:00:00Z")
      end
      in_company do
        converted = converter.convert!(company: company, snapshot_id: later.id, authorize: ->(_locked) { owner })
        expect(converted[:checksum_summary][:mismatch]).to eq(0)
      end
      updated = in_company { original.reload }
      expect(updated).to have_attributes(external_workforce_snapshot_id: later.id, snapshot_record_id: original.snapshot_record_id,
        checksum_status: "verified")

      later_report = restorer.restore(snapshot_id: later.id)
      expect(later_report).to include("intact" => true), later_report.inspect
      expect(later_report.dig("sections", "statements", "updated_by_later_snapshot")).to be_positive
      first_report = restorer.restore(snapshot_id: snapshot.id)
      expect(first_report).to include("intact" => true), first_report.inspect
      # The updated statement still counts for the snapshot it came from.
      originals = in_company { ExternalWorkforceSnapshotRecord.where(snapshot_id: snapshot.id).select(:id) }
      tied = in_company { ExternalWorkforceStatementRecord.where(snapshot_record_id: originals).count }
      expect(first_report.dig("sections", "statements")).to include("total" => tied, "updated_by_later_snapshot" => 1)

      # A latest pointer to another record of the later snapshot fails, even
      # with that record's own checksum beside it.
      impostor = in_company { ExternalWorkforceSnapshotRecord.find_by!(snapshot_id: later.id, record_type: "worker") }
      evidence = updated.summary_evidence.deep_dup
      tamper! do
        updated.update_columns(summary_evidence: evidence.deep_merge("reconciliation_metadata" => {
          "latest_snapshot_record_id" => impostor.id, "latest_source_checksum" => impostor.payload_sha256
        }))
      end
      pointed = restorer.restore(snapshot_id: later.id)
      expect(pointed.dig("sections", "statements", "failures")).to include("id" => updated.id, "problem" => "latest_provenance_missing")
      tamper! { updated.update_columns(summary_evidence: evidence) }

      # A latest checksum that no longer matches what the later snapshot saw fails.
      tamper! do
        evidence = updated.summary_evidence.deep_dup
        evidence["reconciliation_metadata"]["latest_source_checksum"] = "0" * 64
        updated.update_columns(summary_evidence: evidence)
      end
      tampered = restorer.restore(snapshot_id: later.id)
      expect(tampered).to include("intact" => false)
      expect(tampered.dig("sections", "statements", "failures")).to include("id" => updated.id, "problem" => "latest_checksum_mismatch")
    end
  end

  context "with a converted obligation and a later conflicting snapshot" do
    let(:company) { aire_demo_company(name: "Obligation Integrity Demo", organization: organization) }
    let!(:snapshot) do
      enable_phone_clock_for!(company, owner)
      import_history!(company, owner, [
        bundle_record("worker", aire_worker(11, first_name: "Ana", last_name: "Cruz", email: "ana@harborfinch.test")),
        bundle_record("payroll_batch", aire_payroll_batch(101)),
        bundle_record("pay_document_delivery", aire_pay_document_delivery(801, user_id: 11)),
        bundle_record("pay_document_item", aire_pay_document_item(802, pay_document_delivery_id: 801, reference: "stmt-obl-001")),
        bundle_record("payroll_settlement_case", aire_settlement_case(601, origin_payroll_batch_id: 101, source_user_id: 11))
      ], key: "aire-obligations-v1").tap do |imported|
        match_worker!(company, owner, 11, ana)
        in_company do
          ExternalWorkforceHistory::StatementObligationConverter.new.convert!(company: company, snapshot_id: imported.id,
            authorize: ->(_locked) { owner })
        end
      end
    end

    it "restores a snapshot holding a verified obligation, reading its evidence_summary (P1-3)" do
      obligation = in_company { ExternalWorkforcePayrollObligation.where(company_id: company.id).sole }
      expect(obligation).to have_attributes(checksum_status: "verified", obligation_kind: "open_settlement_case")

      report = restorer.restore(snapshot_id: snapshot.id)
      expect(report.dig("sections", "obligations")).to include("total" => 1, "checksum_verified" => 1, "failure_count" => 0, "intact" => true)
      expect(report).to include("intact" => true), report.inspect

      tamper! do
        evidence = obligation.evidence_summary.merge("reconciliation_metadata" => { "latest_snapshot_record_id" => 0 })
        obligation.update_columns(evidence_summary: evidence)
      end
      broken = restorer.restore(snapshot_id: snapshot.id)
      expect(broken.dig("sections", "obligations", "failures")).to include("id" => obligation.id, "problem" => "latest_provenance_missing")
    end

    it "finds the obligation by its original work date when searching by dates alone" do
      obligation = in_company { ExternalWorkforcePayrollObligation.where(company_id: company.id).sole }
      # An obligation without a work period, found only by its original work date.
      tamper! { obligation.update_columns(work_period_start: nil, work_period_end: nil) }
      expect(obligation.original_work_date).to eq(Date.new(2026, 11, 5))
      search = Timekeeping::Retirement::WorkforceEvidenceSearch.new(company: company)
      found = search.search(actor: owner, filters: { work_from: "2026-11-05", work_through: "2026-11-05" })
      expect(found[:obligations].pluck(:id)).to eq([ obligation.id ])
      expect(search.search(actor: owner, filters: { work_from: "2026-11-06", work_through: "2026-11-06" })[:obligations]).to be_empty
    end

    it "ties a row an incoming snapshot conflicted with to that snapshot, so its restore fails (P1-3)" do
      later = import_history!(company, owner, [
        bundle_record("worker", aire_worker(11, first_name: "Ana", last_name: "Cruz", email: "ana@harborfinch.test")),
        bundle_record("pay_document_delivery", aire_pay_document_delivery(801, user_id: 11)),
        bundle_record("pay_document_item", aire_pay_document_item(802, pay_document_delivery_id: 801, reference: "stmt-obl-REWRITTEN"))
      ], key: "aire-obligations-v2", exported_at: "2026-12-08T09:00:00Z")
      in_company do
        ExternalWorkforceHistory::StatementObligationConverter.new.convert!(company: company, snapshot_id: later.id, authorize: ->(_locked) { owner })
      end
      conflicted = in_company { ExternalWorkforceStatementRecord.find_by!(source_record_id: "pay_document_item:802") }
      expect(conflicted).to have_attributes(checksum_status: "mismatch", external_workforce_snapshot_id: snapshot.id)
      expect(conflicted.summary_evidence.dig("checksum_conflict", "conflicting_snapshot_id")).to eq(later.id)

      report = restorer.restore(snapshot_id: later.id)
      expect(report).to include("intact" => false)
      expect(report.dig("sections", "statements", "failures")).to include("id" => conflicted.id, "problem" => "unresolved_checksum_mismatch")
    end
  end

  context "with a finished native conversion" do
    let(:company) { aire_demo_company(name: "Conversion Integrity Demo", organization: organization) }
    let(:history) do
      [
        bundle_record("worker", aire_worker(11, first_name: "Ana", last_name: "Cruz")),
        bundle_record("time_category", aire_category(1, name: "Front desk")),
        bundle_record("schedule_time_preset", aire_preset(41, label: "Opening")),
        bundle_record("schedule", aire_schedule(51, user_id: 11, work_date: "2026-12-22")),
        bundle_record("time_entry", aire_entry(501, user_id: 11, time_category_id: 1))
      ]
    end
    let!(:snapshot) do
      enable_phone_clock_for!(company, owner)
      import_history!(company, owner, history).tap do |imported|
        match_worker!(company, owner, 11, ana)
        convert_snapshot!(company, owner, imported)
      end
    end

    it "reconciles the conversion with its native records, and fails when a native target is gone (P1-4)" do
      clean = restorer.restore(snapshot_id: snapshot.id)
      expect(clean.dig("sections", "audit_links", "conversion_reconciliation")).to include("status" => "completed", "native_targets_missing" => 0,
        "intact" => true)
      expect(clean.dig("sections", "audit_links", "intact")).to be(true)

      tamper! { TimekeepingSchedulePreset.where(company_id: company.id).delete_all }
      broken = restorer.restore(snapshot_id: snapshot.id)
      expect(broken.dig("sections", "audit_links", "conversion_reconciliation")).to include("native_targets_missing" => 1, "intact" => false)
      expect(broken["failed_sections"]).to include("audit_links")
      expect(broken["intact"]).to be(false)
    end

    it "is not intact while the conversion is unfinished (P1-4)" do
      tamper! { ExternalWorkforceConversionRun.where(company_id: company.id).update_all(status: "in_progress") }
      report = restorer.restore(snapshot_id: snapshot.id)
      expect(report.dig("sections", "audit_links", "conversion_reconciliation")).to eq("status" => "in_progress", "intact" => false)
      expect(report["intact"]).to be(false)
    end
  end

  # A live company still on AIRE: Payroll's own import receipts.
  context "with Payroll's import receipts" do
    let(:company) { create(:company, organization: organization, name: "Receipts Live Co") }
    let!(:source) do
      create(:time_tracking_source, company: company, source_type: "aire_services", name: "AIRE",
        expected_source_instance_id: SecureRandom.uuid, source_protocol: "shimizu_time_payroll", source_protocol_version: "1.0",
        identity_verified_at: Time.current, source_capabilities: TimeTracking::Connector::AIRE_CAPABILITIES)
    end
    let!(:snapshot) do
      allow(DemoOutbound).to receive(:allowed?).and_return(true)
      retained_workforce_evidence!(company: company, owner: owner, employee: ana, pay_period: pay_period)
    end
    let(:committed) { create(:pay_period, :committed, company: company, start_date: Date.new(2026, 10, 1), end_date: Date.new(2026, 10, 15),
      pay_date: Date.new(2026, 10, 20)) }
    let(:item) do
      create(:payroll_item, :with_check, company: company, employee: ana, pay_period: committed, check_number: "7001",
        payment_delivery_method: "paper_check", hours_worked: 5, overtime_hours: 1)
    end
    let(:raw) do
      { "batch_id" => "AIRE-PAY-P501", "cutoff_at" => "2026-10-15T23:59:00Z", "schema_version" => "2.0",
        "employees" => [ { "source_user_id" => "11", "adjustments" => [ { "source_time_entry_id" => "501", "line_key" => "current:501",
          "total_hours" => "6.00", "regular_hours" => "5.00", "overtime_hours" => "1.00" } ] } ] }
    end
    let(:checksum) { TimeTracking::CanonicalPayload.checksum(raw) }
    let!(:import) do
      create(:time_tracking_import, :finalized_aire_batch, pay_period: committed, time_tracking_source: source, status: "applied",
        external_batch_id: "AIRE-PAY-P501", external_batch_checksum: checksum, source_payload_hash: checksum,
        raw_payload: raw.merge("export" => { "checksum" => checksum, "checksum_algorithm" => "SHA-256" }))
    end

    def payable_line!(entry_id = "501")
      TimeTrackingEntryAllocation.create!(company: company, time_tracking_source: source, time_tracking_import: import, pay_period: committed,
        payroll_item: item, employee: ana, source_user_id: "11", source_user_uuid: SecureRandom.uuid, source_time_entry_id: entry_id,
        line_key: "current:#{entry_id}", source_kind: "current", original_work_date: committed.start_date,
        total_hours: 6, regular_hours: 5, overtime_hours: 1)
    end

    # What applying (imported) or reconciling a committed batch (committed) records.
    def acknowledge!(status, prefix: "import")
      AirePayrollAcknowledgement.record!(time_tracking_import: import, status: status, occurred_at: Time.current)
      AirePayrollEntryAcknowledgement.record_for_import!(time_tracking_import: import, status: status, occurred_at: Time.current,
        source_event_prefix: prefix)
    end

    def receipts
      restorer.restore(snapshot_id: snapshot.id).dig("sections", "receipts")
    end

    it "recomputes the batch checksum and finds every payable line the payload names allocated and acknowledged (P1-4)" do
      payable_line!
      acknowledge!("imported")

      expect(receipts).to include("time_tracking_imports_finalized" => 1, "time_tracking_imports_checksum_mismatch" => 0,
        "payable_lines_expected" => 1, "payable_lines_unallocated" => 0, "payable_lines_unreconciled" => 0,
        "entry_acknowledgements_missing" => 0, "entry_acknowledgements_unreconciled" => 0, "batch_acknowledgements_missing" => 0,
        "intact" => true)
    end

    it "passes a reconciled committed batch whose acknowledgements are only committed (P1-4)" do
      payable_line!
      acknowledge!("committed", prefix: "reconciliation")
      expect(AirePayrollEntryAcknowledgement.where(time_tracking_import: import).pluck(:status)).to eq([ "committed" ])
      expect(receipts).to include("entry_acknowledgements_missing" => 0, "batch_acknowledgements_missing" => 0, "intact" => true)
    end

    it "fails when a payable line the payload names has no allocation and no acknowledgement (P1-4)" do
      AirePayrollAcknowledgement.record!(time_tracking_import: import, status: "imported", occurred_at: Time.current)
      expect(receipts).to include("payable_lines_expected" => 1, "payable_lines_unallocated" => 1, "entry_acknowledgements_missing" => 1,
        "intact" => false)
    end

    it "fails when a payable line has no acknowledgement or the batch has none (P1-4)" do
      payable_line!
      expect(receipts).to include("entry_acknowledgements_missing" => 1, "batch_acknowledgements_missing" => 1, "intact" => false)
    end

    it "fails on an allocation the stored payload doesn't name (P1-4)" do
      payable_line!
      payable_line!("599")
      acknowledge!("imported")
      expect(receipts).to include("payable_lines_unreconciled" => 1, "intact" => false)
    end

    it "keeps receipt searches inside the snapshot asked for" do
      payable_line!
      acknowledge!("imported")
      search = Timekeeping::Retirement::WorkforceEvidenceSearch.new(company: company)
      other = import_history!(company, owner, [ bundle_record("worker", aire_worker(12, first_name: "Bo", last_name: "Else")) ],
        key: "aire-receipts-other", exported_at: "2026-12-09T09:00:00Z")
      expect(search.search(actor: owner, filters: { source_id: "501", snapshot_id: snapshot.id })[:receipts].size).to eq(1)
      expect(search.search(actor: owner, filters: { source_id: "501", snapshot_id: other.id })[:receipts]).to be_empty
    end

    it "fails when an acknowledgement no longer matches its payable line (P1-4)" do
      payable_line!
      ack = acknowledge!("imported").sole
      tamper! { ack.update_columns(total_hours: 9, regular_hours: 8) }
      expect(receipts).to include("entry_acknowledgements_unreconciled" => 1, "intact" => false)
    end

    it "reports a malformed export block as a checksum mismatch, never an error" do
      tamper! { import.update_columns(raw_payload: import.raw_payload.merge("export" => "not-an-object")) }
      expect(receipts).to include("time_tracking_imports_checksum_mismatch" => 1, "intact" => false)
    end

    it "accepts a pre-line-contract acknowledgement as covering its time entry's line" do
      payable_line!
      AirePayrollAcknowledgement.record!(time_tracking_import: import, status: "imported", occurred_at: Time.current)
      AirePayrollEntryAcknowledgement.create!(time_tracking_import: import, payroll_item: item, source_event_key: "legacy:#{import.id}:501",
        event_id: "cornerstone:entry:legacy-501", source_time_entry_id: "501", source_user_id: "11", status: "imported",
        occurred_at: Time.current)
      expect(receipts).to include("entry_acknowledgements_missing" => 0, "entry_acknowledgements_unreconciled" => 0, "intact" => true)
    end

    it "compares allocation hours to the payload line rounded to cents, as the allocation was recorded" do
      tamper! do
        payload = import.raw_payload.deep_dup
        payload["employees"].first["adjustments"].first.merge!("total_hours" => "6.004", "regular_hours" => "5.004", "overtime_hours" => "1.0")
        payload["export"]["checksum"] = TimeTracking::CanonicalPayload.checksum(payload.except("export"))
        import.update_columns(raw_payload: payload, external_batch_checksum: payload["export"]["checksum"],
          source_payload_hash: payload["export"]["checksum"])
      end
      payable_line!
      acknowledge!("imported")
      expect(receipts).to include("payable_lines_hours_mismatch" => 0, "intact" => true)
    end

    it "fails when an allocation and its acknowledgement both drift from the checksummed payload line's hours" do
      allocation = payable_line!
      ack = acknowledge!("imported").sole
      tamper! do
        TimeTrackingEntryAllocation.where(id: allocation.id).update_all(total_hours: 9, regular_hours: 8)
        ack.update_columns(total_hours: 9, regular_hours: 8)
      end
      expect(receipts).to include("payable_lines_hours_mismatch" => 1, "entry_acknowledgements_unreconciled" => 0, "intact" => false)
    end

    it "fails when a finalized import's stored payload no longer matches its checksum (P1-4)" do
      tamper! { import.update_columns(raw_payload: import.raw_payload.merge("employees" => [ { "source_user_id" => "99" } ])) }
      expect(receipts).to include("time_tracking_imports_checksum_mismatch" => 1, "intact" => false)
    end
  end
end
