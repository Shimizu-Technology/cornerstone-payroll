# frozen_string_literal: true

require "rails_helper"

RSpec.describe "PayrollFilingEvidenceRecorder formal amendments (p1.03)" do
  let(:company) { create(:company) }
  let(:department) { create(:department, company: company) }
  let(:org_admin) { create(:user, company: company, organization: company.organization, role: "org_admin") }
  let(:actor) { create(:user, company: company, organization: company.organization, role: "accountant") }
  let(:evidence_doc) { create(:client_document, company: company, uploaded_by: actor, category: "filing_evidence", visible_to_client: false) }
  let(:source) do
    PayrollFilingSourceSnapshot::Result.new(
      snapshot: { schema_version: "v1", company_id: company.id },
      fingerprint: "a" * 64
    )
  end

  before do
    allow(PayrollFilingSourceSnapshot).to receive(:new).and_return(instance_double(PayrollFilingSourceSnapshot, call: source))
  end

  def enable_switch!(expected_id: nil)
    @switch_activation = ModuleSwitch.turn_on!(
      company,
      ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY,
      actor: org_admin,
      expected_id: expected_id
    )
  end

  def disable_switch!(activation)
    ModuleSwitch.turn_off!(
      company,
      ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY,
      actor: org_admin,
      expected_id: activation.id,
      reason: "Testing switch-off amendment preservation"
    )
  end

  def record_event(event_type:, filing_type: "w1", filing_kind: "amendment", evidence: evidence_doc, uploaded_file_digest: nil, **overrides)
    digest = uploaded_file_digest
    digest = Digest::SHA256.hexdigest("doc-#{evidence.id}") if digest.nil? && evidence.present?
    PayrollFilingEvidenceRecorder.new(
      company: company,
      actor: actor,
      evidence_document: evidence,
      uploaded_file_digest: digest,
      attributes: {
        filing_type: filing_type,
        filing_kind: filing_kind,
        tax_year: 2026,
        quarter: filing_type.in?(PayrollFilingRecord::ANNUAL_TYPES) ? nil : 2,
        event_type: event_type,
        occurred_at: Time.current.iso8601,
        reference_number: "REF-#{SecureRandom.hex(4)}",
        preparer_name: "Dana Accountant",
        notes: "Amendment adjustment details",
        idempotency_key: SecureRandom.uuid,
        **overrides
      }
    ).call
  end

  def create_original(filing_type: "w1", tax_year: 2026, quarter: 2, agency: "", status: "accepted", **extra)
    PayrollFilingRecord.create!(
      company: company,
      filing_type: filing_type,
      tax_year: tax_year,
      quarter: filing_type.in?(PayrollFilingRecord::ANNUAL_TYPES) ? nil : quarter,
      agency: agency,
      filing_kind: "original",
      sequence_number: 1,
      lineage_preserved: true,
      status: status,
      submitted_at: 3.days.ago,
      resolved_at: status == "submitted" ? nil : 2.days.ago,
      confirmation_number: "ORIG-#{SecureRandom.hex(3)}",
      source_fingerprint: "a" * 64,
      **extra
    )
  end

  describe "switch gating and switch-off safety" do
    it "refuses starting or retrying amendments while the switch is OFF, but allows outcome transitions on existing amendments after switch-off" do
      original = create_original(status: "accepted")

      # Switch OFF refuses starting a new formal amendment
      expect do
        record_event(
          event_type: "submitted",
          expected_head_id: original.id,
          expected_effective_baseline_id: original.id
        )
      end.to raise_error(PayrollFilingEvidenceRecorder::Error, /filing corrections module to be enabled/)

      activation = enable_switch!

      t1 = Time.zone.parse("2026-08-01T09:00:00+10:00")
      t2 = Time.zone.parse("2026-08-02T09:00:00+10:00")
      t3 = Time.zone.parse("2026-08-03T09:00:00+10:00")

      amend1_event = record_event(
        event_type: "submitted",
        expected_head_id: original.id,
        expected_effective_baseline_id: original.id,
        occurred_at: t1.iso8601,
        reference_number: "W1-AMEND-1",
        notes: "Corrected Guam W-1 withholding total"
      )
      amend1 = amend1_event.payroll_filing_record.reload
      expect(amend1).to have_attributes(
        filing_kind: "amendment",
        sequence_number: 1,
        supersedes_filing_record_id: original.id,
        effective_baseline_filing_record_id: original.id,
        lineage_preserved: true,
        status: "submitted",
        confirmation_number: "W1-AMEND-1"
      )

      # Turn switch OFF while amendment is in flight
      disable_switch!(activation)

      # Recording agency outcome on existing amendment MUST succeed even when switch is OFF
      reject_event = record_event(
        event_type: "rejected",
        filing_record_id: amend1.id,
        occurred_at: t2.iso8601,
        reference_number: "DRT-AMEND-REJ-1",
        notes: "DRT rejected line 3 calculation"
      )
      expect(reject_event.payroll_filing_record_id).to eq(amend1.id)
      expect(amend1.reload).to have_attributes(
        status: "rejected",
        superseded_at: nil,
        resolved_at: t2,
        confirmation_number: "W1-AMEND-1"
      )

      # Retrying a rejected amendment while switch is OFF MUST be refused
      expect do
        record_event(
          event_type: "resubmitted",
          filing_record_id: amend1.id,
          expected_head_id: amend1.id,
          expected_effective_baseline_id: original.id,
          occurred_at: t3.iso8601,
          reference_number: "W1-AMEND-2",
          notes: "Retry after line 3 fix"
        )
      end.to raise_error(PayrollFilingEvidenceRecorder::Error, /filing corrections module to be enabled/)

      # Re-enable switch -> retry succeeds, then switch OFF -> accepted & correction_needed still work on existing amendment
      activation2 = enable_switch!(expected_id: activation.id)
      retry_event = record_event(
        event_type: "resubmitted",
        filing_record_id: amend1.id,
        expected_head_id: amend1.id,
        expected_effective_baseline_id: original.id,
        occurred_at: t3.iso8601,
        reference_number: "W1-AMEND-2",
        notes: "Retry after line 3 fix"
      )
      amend2 = retry_event.payroll_filing_record.reload

      disable_switch!(activation2)

      record_event(
        event_type: "accepted",
        filing_record_id: amend2.id,
        occurred_at: (t3 + 1.day).iso8601,
        reference_number: "DRT-AMEND-ACC-2",
        notes: "Accepted by DRT"
      )
      expect(amend2.reload.status).to eq("accepted")

      record_event(
        event_type: "correction_needed",
        filing_record_id: amend2.id,
        occurred_at: (t3 + 2.days).iso8601,
        reference_number: "DRT-AMEND-CORR-2",
        notes: "Further notice requires another amendment"
      )
      expect(amend2.reload).to have_attributes(status: "needs_correction", resolved_at: t3 + 1.day)
    end
  end

  describe "sequential amendments, rejected-amendment retries, and anti-forking (409 Conflict)" do
    before { enable_switch! }

    it "supports Accepted A -> Rejected B -> Accepted C -> Amendment D while blocking every stale fork and preserving rejected attempts" do
      original_a = create_original(status: "accepted")
      group_id = SecureRandom.uuid

      t1 = Time.zone.parse("2026-08-01T09:00:00+10:00")
      t2 = Time.zone.parse("2026-08-02T09:00:00+10:00")
      t3 = Time.zone.parse("2026-08-03T09:00:00+10:00")
      t4 = Time.zone.parse("2026-08-04T09:00:00+10:00")
      t5 = Time.zone.parse("2026-08-05T09:00:00+10:00")

      # Submit Amendment B off Accepted A
      event_b = record_event(
        event_type: "submitted",
        expected_head_id: original_a.id,
        expected_effective_baseline_id: original_a.id,
        correction_group_id: group_id,
        occurred_at: t1.iso8601,
        reference_number: "AMEND-B"
      )
      amend_b = event_b.payroll_filing_record.reload

      # Single in-flight guard blocks a concurrent second amendment while B is submitted
      expect do
        record_event(
          event_type: "submitted",
          expected_head_id: amend_b.id,
          expected_effective_baseline_id: original_a.id,
          occurred_at: (t1 + 1.hour).iso8601,
          reference_number: "AMEND-CONCURRENT"
        )
      end.to raise_error(PayrollFilingEvidenceRecorder::Conflict, /already in flight/)

      # Reject B
      record_event(
        event_type: "rejected",
        filing_record_id: amend_b.id,
        occurred_at: t2.iso8601,
        reference_number: "REJ-B",
        notes: "Rejected B for missing schedule"
      )
      expect(amend_b.reload).to have_attributes(status: "rejected", superseded_at: nil)

      # Stale request naming A as expected_head_id after B was rejected MUST conflict
      expect do
        record_event(
          event_type: "submitted",
          expected_head_id: original_a.id,
          expected_effective_baseline_id: original_a.id,
          occurred_at: t3.iso8601,
          reference_number: "FORK-FROM-A"
        )
      end.to raise_error(PayrollFilingEvidenceRecorder::Conflict, /amendment chain changed/)

      # Retry rejected B -> appends C preserving B immutably, effective_baseline=A, correction_group_id=group_id
      event_c = record_event(
        event_type: "resubmitted",
        filing_record_id: amend_b.id,
        expected_head_id: amend_b.id,
        expected_effective_baseline_id: original_a.id,
        occurred_at: t3.iso8601,
        reference_number: "AMEND-C",
        notes: "Resubmitted with attached schedule"
      )
      amend_c = event_c.payroll_filing_record.reload
      expect(amend_b.reload).to have_attributes(status: "rejected", superseded_at: nil, confirmation_number: "AMEND-B")
      expect(amend_c).to have_attributes(
        filing_kind: "amendment",
        sequence_number: 2,
        supersedes_filing_record_id: amend_b.id,
        effective_baseline_filing_record_id: original_a.id,
        correction_group_id: group_id,
        status: "submitted",
        superseded_at: nil,
        confirmation_number: "AMEND-C"
      )

      # Accept C
      record_event(
        event_type: "accepted",
        filing_record_id: amend_c.id,
        occurred_at: t4.iso8601,
        reference_number: "ACC-C",
        notes: "Accepted C"
      )
      expect(amend_c.reload.status).to eq("accepted")

      # Stale fork attempts after Accepted A -> Rejected B -> Accepted C MUST all raise Conflict
      [
        { event_type: "submitted", expected_head_id: original_a.id, expected_effective_baseline_id: original_a.id },
        { event_type: "submitted", expected_head_id: amend_b.id, expected_effective_baseline_id: original_a.id },
        { event_type: "submitted", expected_head_id: amend_c.id, expected_effective_baseline_id: original_a.id },
        { event_type: "submitted", expected_head_id: nil, expected_effective_baseline_id: nil },
        { event_type: "resubmitted", filing_record_id: amend_b.id, expected_head_id: amend_b.id, expected_effective_baseline_id: original_a.id }
      ].each do |stale_attrs|
        expect do
          record_event(occurred_at: t5.iso8601, reference_number: "STALE-#{SecureRandom.hex(2)}", **stale_attrs)
        end.to raise_error(PayrollFilingEvidenceRecorder::Conflict)
      end

      # Mutating non-head B is blocked with Conflict
      expect do
        record_event(
          event_type: "correction_needed",
          filing_record_id: amend_b.id,
          occurred_at: t5.iso8601,
          reference_number: "STALE-NON-HEAD",
          notes: "Cannot mutate earlier amendment"
        )
      end.to raise_error(PayrollFilingEvidenceRecorder::Conflict, /current amendment head/)

      # Fresh sequential Amendment D off Accepted C succeeds with sequence #3 and baseline C
      event_d = record_event(
        event_type: "submitted",
        expected_head_id: amend_c.id,
        expected_effective_baseline_id: amend_c.id,
        occurred_at: t5.iso8601,
        reference_number: "AMEND-D",
        notes: "Second formal amendment after audit"
      )
      expect(event_d.payroll_filing_record).to have_attributes(
        sequence_number: 3,
        supersedes_filing_record_id: amend_c.id,
        effective_baseline_filing_record_id: amend_c.id,
        status: "submitted"
      )
    end

    it "supports External -> Rejected B -> Accepted C anti-forking, strict JSONB validation, and permanent document retention across replacement and switch-off" do
      ext_doc1 = create(:client_document, company: company, uploaded_by: actor, category: "payroll_source", visible_to_client: true, scan_status: "clean")
      ext_doc2 = create(:client_document, company: company, uploaded_by: actor, category: "payroll_source", visible_to_client: true, scan_status: "clean")
      archived_doc = create(:client_document, company: company, uploaded_by: actor, category: "payroll_source", visible_to_client: false, archived_at: 1.hour.ago, archived_by: actor)

      # Reject future original_filed_on date
      expect do
        record_event(
          event_type: "submitted",
          external_original_reference: {
            provider_label: "Prior Provider",
            confirmation_number: "EXT-FUTURE",
            original_filed_on: (Time.current.in_time_zone("Pacific/Guam").to_date + 1.day).iso8601
          }
        )
      end.to raise_error(PayrollFilingEvidenceRecorder::Error, /cannot be in the future/)

      # Reject nested hash inside external_original_reference (never coerce via .to_s)
      expect do
        record_event(
          event_type: "submitted",
          external_original_reference: {
            provider_label: { "document_id" => 7 },
            confirmation_number: "EXT-NESTED",
            original_filed_on: "2026-04-20"
          }
        )
      end.to raise_error(PayrollFilingEvidenceRecorder::Error, /provider label must be a string/)

      # Reject raw document ID inside JSONB
      expect do
        record_event(
          event_type: "submitted",
          external_original_reference: {
            provider_label: "Prior Provider",
            confirmation_number: "EXT-RAW-DOC",
            original_filed_on: "2026-04-20",
            document_id: ext_doc1.id
          }
        )
      end.to raise_error(PayrollFilingEvidenceRecorder::Error, /cannot be stored inside external_original_reference/)

      # Reject attaching an already-archived external original document
      expect do
        record_event(
          event_type: "submitted",
          external_original_reference: {
            provider_label: "Prior Provider",
            confirmation_number: "EXT-ARCHIVED",
            original_filed_on: "2026-04-20",
            original_medium: "electronic",
            efile_required_for_original: true
          },
          external_original_document_id: archived_doc.id
        )
      end.to raise_error(PayrollFilingEvidenceRecorder::Error, /active and unarchived/)

      t1 = Time.zone.parse("2026-08-01T09:00:00+10:00")
      t2 = Time.zone.parse("2026-08-02T09:00:00+10:00")
      t3 = Time.zone.parse("2026-08-03T09:00:00+10:00")
      t4 = Time.zone.parse("2026-08-04T09:00:00+10:00")

      ext_ref = {
        provider_label: "Prior Payroll Co",
        confirmation_number: "PRIOR-Q2-881",
        original_filed_on: "2026-07-15",
        original_medium: "electronic",
        efile_required_for_original: true,
        notes: "Filed by prior provider"
      }

      event_b = record_event(
        event_type: "submitted",
        external_original_reference: ext_ref,
        external_original_document_id: ext_doc1.id,
        occurred_at: t1.iso8601,
        reference_number: "EXT-AMEND-B"
      )
      amend_b = event_b.payroll_filing_record.reload
      expect(amend_b).to have_attributes(
        supersedes_filing_record_id: nil,
        effective_baseline_filing_record_id: nil,
        external_original_document_id: ext_doc1.id,
        sequence_number: 1
      )
      expect(ext_doc1.reload.evidence_retained?).to be(true)

      record_event(
        event_type: "rejected",
        filing_record_id: amend_b.id,
        occurred_at: t2.iso8601,
        reference_number: "EXT-REJ-B",
        notes: "Agency rejected form totals"
      )

      # Retrying a rejected amendment with a different external_original_document_id must fail
      expect do
        record_event(
          event_type: "resubmitted",
          filing_record_id: amend_b.id,
          expected_head_id: amend_b.id,
          expected_effective_baseline_id: nil,
          external_original_document_id: ext_doc2.id,
          occurred_at: t3.iso8601,
          reference_number: "EXT-AMEND-C-BAD-DOC",
          notes: "Should fail because retry must inherit ext_doc1 unchanged"
        )
      end.to raise_error(PayrollFilingEvidenceRecorder::Error, /External original document cannot change when retrying a rejected amendment/)

      # Retry rejected B inheriting ext_doc1 unchanged
      event_c = record_event(
        event_type: "resubmitted",
        filing_record_id: amend_b.id,
        expected_head_id: amend_b.id,
        expected_effective_baseline_id: nil,
        occurred_at: t3.iso8601,
        reference_number: "EXT-AMEND-C",
        notes: "Retrying with corrected form totals"
      )
      amend_c = event_c.payroll_filing_record.reload
      expect(amend_c).to have_attributes(
        supersedes_filing_record_id: amend_b.id,
        effective_baseline_filing_record_id: nil,
        external_original_document_id: ext_doc1.id,
        sequence_number: 2
      )

      record_event(
        event_type: "accepted",
        filing_record_id: amend_c.id,
        occurred_at: t4.iso8601,
        reference_number: "EXT-ACC-C",
        notes: "Accepted"
      )

      # Stale requests naming nil or B after External -> Rejected B -> Accepted C MUST conflict
      [
        { expected_head_id: nil, expected_effective_baseline_id: nil },
        { expected_head_id: amend_b.id, expected_effective_baseline_id: nil },
        { expected_head_id: amend_c.id, expected_effective_baseline_id: nil }
      ].each do |stale|
        expect do
          record_event(event_type: "submitted", occurred_at: (t4 + 1.hour).iso8601, **stale)
        end.to raise_error(PayrollFilingEvidenceRecorder::Conflict)
      end

      # New sequential amendment D off Accepted C can attach ext_doc2 while keeping ext_doc1 retained
      event_d = record_event(
        event_type: "submitted",
        expected_head_id: amend_c.id,
        expected_effective_baseline_id: amend_c.id,
        external_original_document_id: ext_doc2.id,
        occurred_at: (t4 + 2.hours).iso8601,
        reference_number: "EXT-AMEND-D",
        notes: "Second sequential amendment attaching updated prior-provider receipt"
      )
      expect(event_d.payroll_filing_record).to have_attributes(
        supersedes_filing_record_id: amend_c.id,
        effective_baseline_filing_record_id: amend_c.id,
        external_original_document_id: ext_doc2.id,
        sequence_number: 3
      )
      expect(ext_doc2.reload.evidence_retained?).to be(true)

      # Turn switch OFF and confirm BOTH original ext_doc1 and newer ext_doc2 cannot be archived or deleted
      disable_switch!(@switch_activation)

      [ ext_doc1, ext_doc2 ].each do |doc|
        expect { doc.reload.archive_or_destroy!(actor: org_admin) }
          .to raise_error(ClientDocument::RetainedEvidenceError, /retained compliance evidence/)
        expect(doc.reload.destroy).to be(false)
        expect(doc.reload).to have_attributes(evidence_retained: true, archived_at: nil)
      end
    end

    it "preserves an established external-original chain's nil effective baseline even if an in-app original is later accepted" do
      t1 = Time.zone.parse("2026-08-01T09:00:00+10:00")
      t2 = Time.zone.parse("2026-08-02T09:00:00+10:00")
      t3 = Time.zone.parse("2026-08-03T09:00:00+10:00")

      event_b = record_event(
        event_type: "submitted",
        filing_type: "w1",
        quarter: 3,
        external_original_reference: {
          provider_label: "Prior Payroll Co",
          confirmation_number: "PRIOR-Q3-1",
          original_filed_on: "2026-07-15"
        },
        occurred_at: t1.iso8601,
        reference_number: "EXT-B-Q3"
      )
      amend_b = event_b.payroll_filing_record.reload

      record_event(
        event_type: "rejected",
        filing_type: "w1",
        quarter: 3,
        filing_record_id: amend_b.id,
        occurred_at: t2.iso8601,
        reference_number: "EXT-REJ-Q3",
        notes: "Rejected by DRT"
      )

      # Later an in-app original A is recorded and accepted for the same identity
      late_original = create_original(filing_type: "w1", quarter: 3, status: "accepted")

      # Passing late_original.id as expected_effective_baseline_id MUST raise Conflict (baseline stays nil!)
      expect do
        record_event(
          event_type: "resubmitted",
          filing_type: "w1",
          quarter: 3,
          filing_record_id: amend_b.id,
          expected_head_id: amend_b.id,
          expected_effective_baseline_id: late_original.id,
          occurred_at: t3.iso8601,
          reference_number: "EXT-RETRY-BAD-BASE",
          notes: "Should fail with 409 because baseline is still nil"
        )
      end.to raise_error(PayrollFilingEvidenceRecorder::Conflict, /amendment chain changed/)

      # Retrying with expected_effective_baseline_id: nil SUCCEEDS and keeps effective_baseline_filing_record_id: nil
      event_c = record_event(
        event_type: "resubmitted",
        filing_type: "w1",
        quarter: 3,
        filing_record_id: amend_b.id,
        expected_head_id: amend_b.id,
        expected_effective_baseline_id: nil,
        occurred_at: t3.iso8601,
        reference_number: "EXT-RETRY-Q3",
        notes: "Retry with preserved nil baseline"
      )
      expect(event_c.payroll_filing_record).to have_attributes(
        supersedes_filing_record_id: amend_b.id,
        effective_baseline_filing_record_id: nil,
        sequence_number: 2
      )
    end

    it "supports pre-2026 w2_gu_w3_ss legacy -> drt split, rejects 2026 legacy splits, and fails closed for SSA W-2c and Form 941-X submissions/retries" do
      legacy_2025 = create_original(filing_type: "w2_gu_w3_ss", tax_year: 2025, agency: "legacy", status: "accepted")

      # SSA W-2c amendment fails closed on generic endpoint even with bogus correction_record_id
      expect do
        record_event(
          event_type: "submitted",
          filing_type: "w2_gu_w3_ss",
          tax_year: 2025,
          agency: "ssa",
          expected_head_id: legacy_2025.id,
          expected_effective_baseline_id: legacy_2025.id,
          reference_number: "SSA-W2C-OMIT",
          notes: "Missing W-2c batch"
        )
      end.to raise_error(PayrollFilingEvidenceRecorder::Error, /SSA W-2c amendments require a ready W-2c correction batch/)

      expect do
        record_event(
          event_type: "submitted",
          filing_type: "w2_gu_w3_ss",
          tax_year: 2025,
          agency: "ssa",
          expected_head_id: legacy_2025.id,
          expected_effective_baseline_id: legacy_2025.id,
          correction_record_type: "W2cCorrectionBatch",
          correction_record_id: 101,
          reference_number: "SSA-W2C-BOGUS",
          notes: "Bogus W-2c batch ID"
        )
      end.to raise_error(PayrollFilingEvidenceRecorder::Error, /SSA W-2c amendments require a ready W-2c correction batch/)

      # Guam DRT W-2c off 2025 legacy original succeeds via generic amendment path
      drt_event = record_event(
        event_type: "submitted",
        filing_type: "w2_gu_w3_ss",
        tax_year: 2025,
        agency: "drt",
        expected_head_id: legacy_2025.id,
        expected_effective_baseline_id: legacy_2025.id,
        reference_number: "DRT-W2C-2025-1",
        notes: "Guam DRT W-2c correction off 2025 legacy original"
      )
      expect(drt_event.payroll_filing_record).to have_attributes(
        agency: "drt",
        supersedes_filing_record_id: legacy_2025.id,
        effective_baseline_filing_record_id: legacy_2025.id,
        sequence_number: 1
      )

      # Legacy original can no longer take correction_needed or resubmitted
      expect do
        record_event(
          event_type: "correction_needed",
          filing_type: "w2_gu_w3_ss",
          filing_kind: "original",
          tax_year: 2025,
          filing_record_id: legacy_2025.id,
          notes: "Should be blocked"
        )
      end.to raise_error(PayrollFilingEvidenceRecorder::Error, /already has an amendment filed against it/)

      # 2026 legacy W-2 original must not be used as head/baseline for a 2026 DRT amendment
      legacy_2026 = create_original(filing_type: "w2_gu_w3_ss", tax_year: 2026, agency: "legacy", status: "accepted")
      expect do
        record_event(
          event_type: "submitted",
          filing_type: "w2_gu_w3_ss",
          tax_year: 2026,
          agency: "drt",
          expected_head_id: legacy_2026.id,
          expected_effective_baseline_id: legacy_2026.id,
          reference_number: "DRT-W2C-2026-BAD",
          notes: "2026 legacy original cannot split to DRT"
        )
      end.to raise_error(PayrollFilingEvidenceRecorder::Conflict, /amendment chain changed/)

      # Outcomes on an ALREADY-EXISTING SSA W-2c amendment still work normally, while retry fails closed
      existing_ssa = PayrollFilingRecord.create!(
        company: company,
        filing_type: "w2_gu_w3_ss",
        tax_year: 2025,
        agency: "ssa",
        filing_kind: "amendment",
        sequence_number: 1,
        lineage_preserved: true,
        supersedes_filing_record: legacy_2025,
        effective_baseline_filing_record: legacy_2025,
        status: "submitted",
        submitted_at: 2.hours.ago,
        confirmation_number: "SSA-W2C-EXIST-1",
        source_fingerprint: "a" * 64
      )
      record_event(
        event_type: "rejected",
        filing_type: "w2_gu_w3_ss",
        tax_year: 2025,
        agency: "ssa",
        filing_record_id: existing_ssa.id,
        reference_number: "SSA-REJ-1",
        notes: "SSA rejected formatting"
      )
      expect(existing_ssa.reload.status).to eq("rejected")

      expect do
        record_event(
          event_type: "resubmitted",
          filing_type: "w2_gu_w3_ss",
          tax_year: 2025,
          agency: "ssa",
          filing_record_id: existing_ssa.id,
          expected_head_id: existing_ssa.id,
          expected_effective_baseline_id: legacy_2025.id,
          correction_record_type: "W2cCorrectionBatch",
          correction_record_id: 101,
          reference_number: "SSA-W2C-RETRY-BLOCKED",
          notes: "Retry should fail closed"
        )
      end.to raise_error(PayrollFilingEvidenceRecorder::Error, /SSA W-2c amendments require a ready W-2c correction batch/)
    end

    it "rejects amendments started off submitted or rejected originals, fails closed for Form 941-X creation/retry, and allows outcomes on existing 941-X tracks" do
      submitted_orig = create_original(filing_type: "w1", quarter: 1, status: "submitted")
      expect do
        record_event(event_type: "submitted", filing_type: "w1", quarter: 1, expected_head_id: submitted_orig.id, expected_effective_baseline_id: submitted_orig.id)
      end.to raise_error(PayrollFilingEvidenceRecorder::Error, /Wait for the original filing agency outcome/)

      rejected_orig = create_original(filing_type: "w1", quarter: 3, status: "rejected")
      expect do
        record_event(event_type: "submitted", filing_type: "w1", quarter: 3, expected_head_id: rejected_orig.id, expected_effective_baseline_id: rejected_orig.id)
      end.to raise_error(PayrollFilingEvidenceRecorder::Error, /resubmit a rejected original instead/)

      orig_941 = create_original(filing_type: "federal_941", quarter: 2, status: "accepted")
      expect do
        record_event(event_type: "submitted", filing_type: "federal_941", quarter: 2, amendment_track: "", expected_head_id: orig_941.id, expected_effective_baseline_id: orig_941.id)
      end.to raise_error(PayrollFilingEvidenceRecorder::Error, /amendment track \(adjustment or claim\)/)

      # Form 941-X adjustment and claim submissions fail closed even with bogus correction_record_id
      %w[adjustment claim].each do |track|
        expect do
          record_event(
            event_type: "submitted",
            filing_type: "federal_941",
            quarter: 2,
            amendment_track: track,
            expected_head_id: orig_941.id,
            expected_effective_baseline_id: orig_941.id,
            correction_record_type: "Form941xCorrection",
            correction_record_id: 501,
            reference_number: "941X-#{track.upcase}-BLOCKED"
          )
        end.to raise_error(PayrollFilingEvidenceRecorder::Error, /Form 941-X amendments require a ready Form 941-X correction record/)
      end

      # Outcomes on ALREADY-EXISTING 941-X adjustment and claim records work independently
      adj = PayrollFilingRecord.create!(
        company: company,
        filing_type: "federal_941",
        tax_year: 2026,
        quarter: 2,
        filing_kind: "amendment",
        amendment_track: "adjustment",
        sequence_number: 1,
        lineage_preserved: true,
        supersedes_filing_record: orig_941,
        effective_baseline_filing_record: orig_941,
        status: "submitted",
        submitted_at: 2.hours.ago,
        confirmation_number: "941X-ADJ-1",
        source_fingerprint: "a" * 64
      )
      claim = PayrollFilingRecord.create!(
        company: company,
        filing_type: "federal_941",
        tax_year: 2026,
        quarter: 2,
        filing_kind: "amendment",
        amendment_track: "claim",
        sequence_number: 1,
        lineage_preserved: true,
        supersedes_filing_record: orig_941,
        effective_baseline_filing_record: orig_941,
        status: "submitted",
        submitted_at: 2.hours.ago,
        confirmation_number: "941X-CLAIM-1",
        source_fingerprint: "a" * 64
      )

      record_event(
        event_type: "accepted",
        filing_type: "federal_941",
        quarter: 2,
        amendment_track: "adjustment",
        filing_record_id: adj.id,
        reference_number: "IRS-ACC-ADJ",
        notes: "Adjustment accepted"
      )
      record_event(
        event_type: "rejected",
        filing_type: "federal_941",
        quarter: 2,
        amendment_track: "claim",
        filing_record_id: claim.id,
        reference_number: "IRS-REJ-CLAIM",
        notes: "Claim rejected"
      )
      expect(adj.reload.status).to eq("accepted")
      expect(claim.reload.status).to eq("rejected")

      # Retrying a rejected 941-X claim also fails closed
      expect do
        record_event(
          event_type: "resubmitted",
          filing_type: "federal_941",
          quarter: 2,
          amendment_track: "claim",
          filing_record_id: claim.id,
          expected_head_id: claim.id,
          expected_effective_baseline_id: orig_941.id,
          correction_record_type: "Form941xCorrection",
          correction_record_id: 502,
          reference_number: "941X-CLAIM-RETRY-BLOCKED"
        )
      end.to raise_error(PayrollFilingEvidenceRecorder::Error, /Form 941-X amendments require a ready Form 941-X correction record/)
    end
  end

  describe "non-W-2c/941-X amendment readiness and Form 500 non-mutation" do
    before { enable_switch! }

    it "bypasses original readiness gates across DRT W-2c, 1099-NEC, W-1, SWICA, and Form 500 while requiring evidence and notes" do
      # Notice: NO QuarterlyCompliancePacket, NO W2FilingReadiness, NO Form1099FilingReadiness, NO AnnualFilingDownloads!
      [
        { filing_type: "w2_gu_w3_ss", agency: "drt" },
        { filing_type: "form_1099_nec", agency: "drt" },
        { filing_type: "w1", quarter: 2, agency: "" },
        { filing_type: "swica", quarter: 2, agency: "" },
        { filing_type: "form_500_payment", quarter: 2, agency: "" }
      ].each do |spec_case|
        orig = create_original(**spec_case, status: "accepted")

        # Missing evidence file is rejected even on 2026 annual DRT / 1099-NEC amendments
        expect do
          record_event(
            event_type: "submitted",
            evidence: nil,
            expected_head_id: orig.id,
            expected_effective_baseline_id: orig.id,
            **spec_case
          )
        end.to raise_error(PayrollFilingEvidenceRecorder::Error, /agency receipt or response file/)

        # Blank reason notes are rejected
        expect do
          record_event(
            event_type: "submitted",
            notes: "",
            expected_head_id: orig.id,
            expected_effective_baseline_id: orig.id,
            **spec_case
          )
        end.to raise_error(PayrollFilingEvidenceRecorder::Error, /Describe the amendment reason/)

        event = record_event(
          event_type: "submitted",
          expected_head_id: orig.id,
          expected_effective_baseline_id: orig.id,
          notes: "Amended #{spec_case[:filing_type]} after reconciliation",
          **spec_case
        )
        expect(event.payroll_filing_record).to have_attributes(
          filing_kind: "amendment",
          filing_type: spec_case[:filing_type],
          status: "submitted"
        )
      end
    end

    it "records Form 500 supplemental/corrected deposit amendments without mutating pay periods, payroll items, checks, or payroll liability balances" do
      employee = create(:employee, company: company, department: department)
      period = create(
        :pay_period,
        :committed,
        company: company,
        start_date: Date.new(2026, 4, 1),
        end_date: Date.new(2026, 4, 14),
        pay_date: Date.new(2026, 4, 18)
      )
      item = create(
        :payroll_item,
        company: company,
        employee: employee,
        pay_period: period,
        gross_pay: 2_500,
        withholding_tax: 325,
        net_pay: 1_980
      )
      posting = PayrollLiabilityPosting.create!(
        company: company,
        pay_period: period,
        posted_by: actor,
        posting_type: "commit",
        liability_date: period.pay_date,
        posted_at: Time.current,
        idempotency_key: SecureRandom.uuid
      )
      entry = PayrollLiabilityEntry.create!(
        payroll_liability_posting: posting,
        company: company,
        payroll_item: item,
        component_key: "guam_withholding",
        category: "guam_income_tax_withheld",
        authority: "guam_drt",
        amount: 325.00
      )
      check = create(:non_employee_check, company: company, amount: 325.00)
      orig_500 = create_original(filing_type: "form_500_payment", quarter: 2, status: "accepted")

      before_state = {
        pay_period: period.reload.attributes.slice("status", "correction_status", "pay_date"),
        payroll_item: item.reload.attributes.slice("gross_pay", "withholding_tax", "net_pay", "voided"),
        check: check.reload.attributes.slice("amount", "voided", "paid_at"),
        postings_count: PayrollLiabilityPosting.where(company: company).count,
        entries_sum: PayrollLiabilityEntry.where(company: company).sum(:amount),
        allocations_count: PayrollLiabilityCheckAllocation.where(company: company).count
      }

      event = record_event(
        event_type: "submitted",
        filing_type: "form_500_payment",
        quarter: 2,
        expected_head_id: orig_500.id,
        expected_effective_baseline_id: orig_500.id,
        reference_number: "FORM500-SUPP-99",
        notes: "Supplemental Form 500 deposit receipt stamped at bank"
      )
      expect(event.payroll_filing_record).to have_attributes(
        filing_type: "form_500_payment",
        filing_kind: "amendment",
        supersedes_filing_record_id: orig_500.id,
        effective_baseline_filing_record_id: orig_500.id
      )

      after_state = {
        pay_period: period.reload.attributes.slice("status", "correction_status", "pay_date"),
        payroll_item: item.reload.attributes.slice("gross_pay", "withholding_tax", "net_pay", "voided"),
        check: check.reload.attributes.slice("amount", "voided", "paid_at"),
        postings_count: PayrollLiabilityPosting.where(company: company).count,
        entries_sum: PayrollLiabilityEntry.where(company: company).sum(:amount),
        allocations_count: PayrollLiabilityCheckAllocation.where(company: company).count
      }

      expect(after_state).to eq(before_state)
      expect(entry.reload.amount).to eq(325.00)
    end
  end

  describe "direct service full-target idempotency enforcement" do
    before { enable_switch! }

    it "replays identically on exact match and raises Conflict on any target, sequence, occurred_at, correction_group_id, or digest mismatch" do
      orig = create_original(filing_type: "w1", quarter: 2, status: "accepted")
      digest1 = Digest::SHA256.hexdigest("receipt-bytes-v1")
      digest2 = Digest::SHA256.hexdigest("receipt-bytes-v2")
      key = SecureRandom.uuid
      group_g = "group-g-1"
      t1 = Time.zone.parse("2026-08-01T10:00:00+10:00").iso8601

      base_attrs = {
        filing_type: "w1",
        filing_kind: "amendment",
        tax_year: 2026,
        quarter: 2,
        event_type: "submitted",
        expected_head_id: orig.id,
        expected_effective_baseline_id: orig.id,
        expected_sequence_number: 1,
        correction_group_id: group_g,
        occurred_at: t1,
        reference_number: "W1-IDEM-1",
        preparer_name: "Dana Accountant",
        notes: "Quarterly wage adjustment",
        idempotency_key: key
      }

      recorder1 = PayrollFilingEvidenceRecorder.new(
        company: company,
        actor: actor,
        attributes: base_attrs,
        evidence_document: evidence_doc,
        uploaded_file_digest: digest1
      )
      event1 = recorder1.call
      expect(recorder1.replayed?).to be(false)
      expect(event1).to have_attributes(
        request_occurred_at_omitted: false,
        request_correction_group_id: group_g,
        request_evidence_digest: digest1
      )

      # Exact replay returns existing event without creating another record (and never calls R2StorageService)
      expect(R2StorageService).not_to receive(:new)
      recorder2 = PayrollFilingEvidenceRecorder.new(
        company: company,
        actor: actor,
        attributes: base_attrs,
        evidence_document: evidence_doc,
        uploaded_file_digest: digest1
      )
      event2 = recorder2.call
      expect(recorder2.replayed?).to be(true)
      expect(event2.id).to eq(event1.id)
      expect(PayrollFilingEvent.where(company: company).count).to eq(1)

      # Any changed binding field (including omitting occurred_at!) raises Conflict
      [
        { expected_head_id: event1.payroll_filing_record_id },
        { expected_effective_baseline_id: event1.payroll_filing_record_id },
        { expected_sequence_number: 2 },
        { occurred_at: nil },
        { correction_group_id: "group-h-2" },
        { correction_group_id: nil },
        { filing_kind: "original" }
      ].each do |diff|
        expect do
          PayrollFilingEvidenceRecorder.new(
            company: company,
            actor: actor,
            attributes: base_attrs.merge(diff),
            evidence_document: evidence_doc,
            uploaded_file_digest: digest1
          ).call
        end.to raise_error(PayrollFilingEvidenceRecorder::Conflict, /already used for different filing evidence/)
      end

      # Different or omitted evidence digest raises Conflict
      [ digest2, nil ].each do |bad_digest|
        expect do
          PayrollFilingEvidenceRecorder.new(
            company: company,
            actor: actor,
            attributes: base_attrs,
            evidence_document: evidence_doc,
            uploaded_file_digest: bad_digest
          ).call
        end.to raise_error(PayrollFilingEvidenceRecorder::Conflict, /already used for different filing evidence/)
      end

      # Retrying a rejected amendment in group G with conflicting correction_group_id "H" fails before writing
      amend_b = event1.payroll_filing_record.reload
      record_event(
        event_type: "rejected",
        filing_type: "w1",
        quarter: 2,
        filing_record_id: amend_b.id,
        occurred_at: (Time.zone.parse(t1) + 1.hour).iso8601,
        reference_number: "DRT-REJ-G",
        notes: "Rejected"
      )

      expect do
        record_event(
          event_type: "resubmitted",
          filing_type: "w1",
          quarter: 2,
          filing_record_id: amend_b.id,
          expected_head_id: amend_b.id,
          expected_effective_baseline_id: orig.id,
          correction_group_id: "group-h-conflict",
          occurred_at: (Time.zone.parse(t1) + 2.hours).iso8601,
          reference_number: "W1-RETRY-BAD-GROUP",
          notes: "Conflicting group ID"
        )
      end.to raise_error(PayrollFilingEvidenceRecorder::Conflict, /Correction group cannot change/)
      expect(PayrollFilingRecord.where(company: company, filing_kind: "amendment").count).to eq(1)

      # Retrying with matching group G succeeds and replays cleanly with same idempotency_key
      retry_key = SecureRandom.uuid
      retry_attrs = {
        filing_type: "w1",
        filing_kind: "amendment",
        tax_year: 2026,
        quarter: 2,
        event_type: "resubmitted",
        filing_record_id: amend_b.id,
        expected_head_id: amend_b.id,
        expected_effective_baseline_id: orig.id,
        correction_group_id: group_g,
        occurred_at: (Time.zone.parse(t1) + 2.hours).iso8601,
        reference_number: "W1-RETRY-G",
        preparer_name: "Dana Accountant",
        notes: "Retrying with same group G",
        idempotency_key: retry_key
      }
      retry_event = PayrollFilingEvidenceRecorder.new(
        company: company,
        actor: actor,
        attributes: retry_attrs,
        evidence_document: evidence_doc,
        uploaded_file_digest: digest1
      ).call
      expect(retry_event.request_correction_group_id).to eq(group_g)

      replay_retry = PayrollFilingEvidenceRecorder.new(
        company: company,
        actor: actor,
        attributes: retry_attrs,
        evidence_document: evidence_doc,
        uploaded_file_digest: digest1
      )
      expect(replay_retry.call.id).to eq(retry_event.id)
      expect(replay_retry.replayed?).to be(true)

      # Replaying with omitted correction_group_id conflicts because original retry explicitly passed group_g
      expect do
        PayrollFilingEvidenceRecorder.new(
          company: company,
          actor: actor,
          attributes: retry_attrs.merge(correction_group_id: nil),
          evidence_document: evidence_doc,
          uploaded_file_digest: digest1
        ).call
      end.to raise_error(PayrollFilingEvidenceRecorder::Conflict, /already used for different filing evidence/)
    end
  end

  describe "replay normalization, evidence binding, and amended-original guards" do
    before { enable_switch! }

    def original_outcome_attrs(record, **overrides)
      {
        filing_type: record.filing_type,
        filing_kind: "original",
        tax_year: record.tax_year,
        quarter: record.quarter,
        filing_record_id: record.id,
        event_type: "accepted",
        occurred_at: Time.zone.parse("2026-08-01T10:00:00+10:00").iso8601,
        reference_number: "W1-ACC-1",
        preparer_name: "Dana Accountant",
        idempotency_key: SecureRandom.uuid,
        **overrides
      }
    end

    def call_recorder(attributes, evidence: evidence_doc, uploaded_file_digest: nil)
      recorder = PayrollFilingEvidenceRecorder.new(
        company: company,
        actor: actor,
        attributes: attributes,
        evidence_document: evidence,
        uploaded_file_digest: uploaded_file_digest
      )
      [ recorder.call, recorder.replayed? ]
    end

    def external_root_amendment(filing_type: "w1", tax_year: 2026, quarter: 2, agency: "")
      PayrollFilingRecord.create!(
        company: company,
        filing_type: filing_type,
        tax_year: tax_year,
        quarter: quarter,
        agency: agency,
        filing_kind: "amendment",
        sequence_number: 1,
        lineage_preserved: true,
        external_original_reference: {
          "provider_label" => "Prior Payroll Co",
          "confirmation_number" => "PRIOR-#{SecureRandom.hex(3)}",
          "original_filed_on" => "2026-01-25"
        },
        status: "accepted",
        submitted_at: 2.days.ago,
        resolved_at: 1.day.ago,
        confirmation_number: "EXT-#{SecureRandom.hex(3)}",
        source_fingerprint: "a" * 64
      )
    end

    it "replays blank notes and a whitespace-only target as omitted, and still rejects a malformed or different target" do
      original = create_original(status: "submitted")
      attrs = original_outcome_attrs(original, notes: " ", filing_record_id: original.id)
      event, = call_recorder(attrs)
      expect(event.notes).to be_nil

      [ { notes: " " }, { notes: nil }, { notes: "" } ].each do |variant|
        replay, replayed = call_recorder(attrs.merge(variant))
        expect(replayed).to be(true)
        expect(replay.id).to eq(event.id)
      end
      expect { call_recorder(attrs.merge(notes: "Accepted by DRT")) }
        .to raise_error(PayrollFilingEvidenceRecorder::Conflict, /already used for different filing evidence/)

      q3_original = create_original(quarter: 3, status: "accepted")
      omitted = {
        filing_type: "w1",
        filing_kind: "amendment",
        tax_year: 2026,
        quarter: 3,
        event_type: "submitted",
        filing_record_id: " ",
        expected_head_id: q3_original.id,
        expected_effective_baseline_id: q3_original.id,
        occurred_at: Time.zone.parse("2026-08-01T10:00:00+10:00").iso8601,
        reference_number: "W1-AMEND-WS",
        preparer_name: "Dana Accountant",
        notes: "Corrected Q3 withholding",
        idempotency_key: SecureRandom.uuid
      }
      omitted_event, = call_recorder(omitted)
      expect(omitted_event.request_target_omitted).to be(true)
      _, replayed = call_recorder(omitted.merge(filing_record_id: nil))
      expect(replayed).to be(true)
      _, replayed = call_recorder(omitted.merge(filing_record_id: " "))
      expect(replayed).to be(true)
      %w[abc 0 -1].each do |bad_id|
        expect { call_recorder(omitted.merge(filing_record_id: bad_id)) }
          .to raise_error(PayrollFilingEvidenceRecorder::Conflict, /already used for different filing evidence/)
        expect { call_recorder(omitted.merge(filing_record_id: bad_id, idempotency_key: SecureRandom.uuid)) }
          .to raise_error(PayrollFilingEvidenceRecorder::Error, /Filing record not found/)
      end
    end

    it "rejects a time-only occurred_at that has no calendar date" do
      original = create_original(status: "submitted")
      expect { call_recorder(original_outcome_attrs(original, occurred_at: "09:00")) }
        .to raise_error(PayrollFilingEvidenceRecorder::Error, /Event date and time is invalid/)
      expect(original.reload.status).to eq("submitted")

      event, = call_recorder(original_outcome_attrs(original, occurred_at: "2026-08-01"))
      expect(event.occurred_at).to eq(PayrollBusinessClock.zone.parse("2026-08-01"))
    end

    it "raises a storage outage while replaying a pre-deploy event instead of reporting a conflict" do
      original = create_original(status: "submitted")
      evidence_doc.update!(file_key: "filing_evidence/pre-deploy-outage.txt")
      occurred_at = 2.hours.ago.change(usec: 0)
      key = SecureRandom.uuid
      PayrollFilingEvent.create!(
        payroll_filing_record: original,
        company: company,
        recorded_by: actor,
        evidence_document: evidence_doc,
        event_type: "accepted",
        from_status: "submitted",
        to_status: "accepted",
        occurred_at: occurred_at,
        reference_number: "PRE-DEPLOY-ACC",
        preparer_name: "Dana Accountant",
        source_fingerprint: "a" * 64,
        source_snapshot: { schema_version: "v1" },
        request_target_record_id: nil,
        request_target_omitted: false,
        request_filing_kind: nil,
        request_occurred_at_omitted: nil,
        request_evidence_digest: nil,
        idempotency_key: key
      )
      allow_any_instance_of(R2StorageService).to receive(:download).and_raise(R2StorageService::DownloadError, "Storage outage")

      expect do
        call_recorder(
          original_outcome_attrs(original, filing_record_id: nil, occurred_at: occurred_at.iso8601, reference_number: "PRE-DEPLOY-ACC", idempotency_key: key),
          uploaded_file_digest: Digest::SHA256.hexdigest("receipt")
        )
      end.to raise_error(R2StorageService::DownloadError)
    end

    it "binds a preselected evidence document to the idempotency key when no upload digest is given" do
      original = create_original(status: "submitted")
      other_doc = create(:client_document, company: company, uploaded_by: actor, category: "filing_evidence", visible_to_client: false)
      attrs = original_outcome_attrs(original)

      event, = call_recorder(attrs, evidence: evidence_doc)
      expect(event.request_evidence_digest).to match(/\A[0-9a-f]{64}\z/)
      replay, replayed = call_recorder(attrs, evidence: evidence_doc)
      expect([ replay.id, replayed ]).to eq([ event.id, true ])
      expect { call_recorder(attrs, evidence: other_doc) }
        .to raise_error(PayrollFilingEvidenceRecorder::Conflict, /already used for different filing evidence/)
    end

    it "refuses correction record links on amendment outcome events" do
      original = create_original(status: "accepted")
      amendment = record_event(
        event_type: "submitted",
        expected_head_id: original.id,
        expected_effective_baseline_id: original.id
      ).payroll_filing_record

      expect do
        record_event(
          event_type: "accepted",
          filing_record_id: amendment.id,
          correction_record_type: "Form941xCorrection",
          correction_record_id: 999_999
        )
      end.to raise_error(PayrollFilingEvidenceRecorder::Error, /Correction record links can only be set when submitting or resubmitting an amendment/)
      expect(amendment.reload.status).to eq("submitted")
    end

    it "refuses a new original or an original correction once an external-original amendment exists for the filing" do
      external_root_amendment(quarter: 2)
      new_original = {
        filing_type: "w1",
        tax_year: 2026,
        quarter: 2,
        event_type: "submitted",
        reference_number: "W1-NEW-ORIG",
        preparer_name: "Dana Accountant",
        signer_name: "Authorized Owner",
        idempotency_key: SecureRandom.uuid
      }
      expect { call_recorder(new_original) }.to raise_error(PayrollFilingEvidenceRecorder::Error, /An amendment already exists for this filing/)
      expect(PayrollFilingRecord.originals.where(company: company, quarter: 2)).to be_empty

      external_root_amendment(quarter: 3)
      accepted = create_original(quarter: 3, status: "accepted")
      expect { call_recorder(original_outcome_attrs(accepted, quarter: 3, event_type: "correction_needed", notes: "Agency notice")) }
        .to raise_error(PayrollFilingEvidenceRecorder::Error, /already has an amendment filed against it/)

      external_root_amendment(filing_type: "w2_gu_w3_ss", tax_year: 2025, quarter: nil, agency: "drt")
      legacy = create_original(filing_type: "w2_gu_w3_ss", tax_year: 2025, agency: "legacy", status: "accepted_with_errors")
      expect do
        call_recorder(original_outcome_attrs(legacy, event_type: "resubmitted", signer_name: "Authorized Owner"))
      end.to raise_error(PayrollFilingEvidenceRecorder::Error, /already has an amendment filed against it/)
      expect(accepted.reload.status).to eq("accepted")
      expect(legacy.reload.status).to eq("accepted_with_errors")
    end
  end
end
