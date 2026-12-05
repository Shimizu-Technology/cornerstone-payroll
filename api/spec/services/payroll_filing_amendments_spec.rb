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

  def record_event(event_type:, filing_type: "w1", filing_kind: "amendment", evidence: evidence_doc, **overrides)
    PayrollFilingEvidenceRecorder.new(
      company: company,
      actor: actor,
      evidence_document: evidence,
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
            original_filed_on: (Time.zone.today + 1.day).iso8601
          }
        )
      end.to raise_error(PayrollFilingEvidenceRecorder::Error, /cannot be in the future/)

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
        notes: "Wrong prior-provider receipt attached"
      )

      # Retry rejected B replacing external_original_document_id with ext_doc2
      event_c = record_event(
        event_type: "resubmitted",
        filing_record_id: amend_b.id,
        expected_head_id: amend_b.id,
        expected_effective_baseline_id: nil,
        external_original_document_id: ext_doc2.id,
        occurred_at: t3.iso8601,
        reference_number: "EXT-AMEND-C",
        notes: "Retrying with corrected prior-provider receipt"
      )
      amend_c = event_c.payroll_filing_record.reload
      expect(amend_c).to have_attributes(
        supersedes_filing_record_id: amend_b.id,
        effective_baseline_filing_record_id: nil,
        external_original_document_id: ext_doc2.id,
        sequence_number: 2
      )
      expect(ext_doc2.reload.evidence_retained?).to be(true)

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

      # Turn switch OFF and confirm BOTH replaced ext_doc1 and active ext_doc2 cannot be archived or deleted
      disable_switch!(@switch_activation)

      [ ext_doc1, ext_doc2 ].each do |doc|
        expect { doc.reload.archive_or_destroy!(actor: org_admin) }
          .to raise_error(ClientDocument::RetainedEvidenceError, /retained compliance evidence/)
        expect(doc.reload.destroy).to be(false)
        expect(doc.reload).to have_attributes(evidence_retained: true, archived_at: nil)
      end
    end

    it "supports pre-2026 w2_gu_w3_ss legacy -> ssa & drt independent splits and blocks original resubmitted/correction_needed" do
      legacy = create_original(filing_type: "w2_gu_w3_ss", tax_year: 2025, agency: "legacy", status: "accepted")

      ssa_event = record_event(
        event_type: "submitted",
        filing_type: "w2_gu_w3_ss",
        tax_year: 2025,
        agency: "ssa",
        expected_head_id: legacy.id,
        expected_effective_baseline_id: legacy.id,
        correction_record_type: "W2cCorrectionBatch",
        correction_record_id: 101,
        reference_number: "SSA-W2C-2025-1",
        notes: "SSA W-2c correction off 2025 legacy original"
      )
      drt_event = record_event(
        event_type: "submitted",
        filing_type: "w2_gu_w3_ss",
        tax_year: 2025,
        agency: "drt",
        expected_head_id: legacy.id,
        expected_effective_baseline_id: legacy.id,
        reference_number: "DRT-W2C-2025-1",
        notes: "Guam DRT W-2c correction off 2025 legacy original"
      )

      expect(ssa_event.payroll_filing_record).to have_attributes(
        agency: "ssa",
        supersedes_filing_record_id: legacy.id,
        effective_baseline_filing_record_id: legacy.id,
        sequence_number: 1
      )
      expect(drt_event.payroll_filing_record).to have_attributes(
        agency: "drt",
        supersedes_filing_record_id: legacy.id,
        effective_baseline_filing_record_id: legacy.id,
        sequence_number: 1
      )
      expect(ssa_event).to have_attributes(correction_record_type: "W2cCorrectionBatch", correction_record_id: 101)

      # Legacy original can no longer take correction_needed or resubmitted
      expect do
        record_event(
          event_type: "correction_needed",
          filing_type: "w2_gu_w3_ss",
          filing_kind: "original",
          tax_year: 2025,
          filing_record_id: legacy.id,
          notes: "Should be blocked"
        )
      end.to raise_error(PayrollFilingEvidenceRecorder::Error, /already has an amendment filed against it/)
    end

    it "rejects amendments started off submitted or rejected originals and supports dual Form 941-X tracks" do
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

      adj = record_event(
        event_type: "submitted",
        filing_type: "federal_941",
        quarter: 2,
        amendment_track: "adjustment",
        expected_head_id: orig_941.id,
        expected_effective_baseline_id: orig_941.id,
        correction_record_type: "Form941xCorrection",
        correction_record_id: 501,
        reference_number: "941X-ADJ-1"
      )
      claim = record_event(
        event_type: "submitted",
        filing_type: "federal_941",
        quarter: 2,
        amendment_track: "claim",
        expected_head_id: orig_941.id,
        expected_effective_baseline_id: orig_941.id,
        correction_record_type: "Form941xCorrection",
        correction_record_id: 502,
        reference_number: "941X-CLAIM-1"
      )
      expect(adj.payroll_filing_record).to have_attributes(amendment_track: "adjustment", sequence_number: 1)
      expect(claim.payroll_filing_record).to have_attributes(amendment_track: "claim", sequence_number: 1)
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

    it "replays identically on exact match and raises Conflict on any target/sequence/track/document mismatch" do
      orig = create_original(filing_type: "federal_941", quarter: 2, status: "accepted")
      other_doc = create(:client_document, company: company, uploaded_by: actor, category: "filing_evidence", visible_to_client: false)
      key = SecureRandom.uuid
      t1 = Time.zone.parse("2026-08-01T10:00:00+10:00").iso8601

      base_attrs = {
        filing_type: "federal_941",
        filing_kind: "amendment",
        amendment_track: "adjustment",
        tax_year: 2026,
        quarter: 2,
        event_type: "submitted",
        expected_head_id: orig.id,
        expected_effective_baseline_id: orig.id,
        expected_sequence_number: 1,
        correction_record_type: "Form941xCorrection",
        correction_record_id: 77,
        occurred_at: t1,
        reference_number: "941X-IDEM-1",
        preparer_name: "Dana Accountant",
        notes: "Quarterly wage adjustment",
        idempotency_key: key
      }

      recorder1 = PayrollFilingEvidenceRecorder.new(company: company, actor: actor, attributes: base_attrs, evidence_document: evidence_doc)
      event1 = recorder1.call
      expect(recorder1.replayed?).to be(false)

      # Exact replay returns existing event without creating another record
      recorder2 = PayrollFilingEvidenceRecorder.new(company: company, actor: actor, attributes: base_attrs, evidence_document: evidence_doc)
      event2 = recorder2.call
      expect(recorder2.replayed?).to be(true)
      expect(event2.id).to eq(event1.id)
      expect(PayrollFilingEvent.where(company: company).count).to eq(1)

      # Any changed binding field raises Conflict
      [
        { expected_head_id: event1.payroll_filing_record_id },
        { expected_effective_baseline_id: event1.payroll_filing_record_id },
        { amendment_track: "claim" },
        { expected_sequence_number: 2 },
        { correction_record_id: 78 },
        { filing_kind: "original", amendment_track: "", correction_record_type: nil, correction_record_id: nil }
      ].each do |diff|
        expect do
          PayrollFilingEvidenceRecorder.new(
            company: company,
            actor: actor,
            attributes: base_attrs.merge(diff),
            evidence_document: evidence_doc
          ).call
        end.to raise_error(PayrollFilingEvidenceRecorder::Conflict, /already used for different filing evidence/)
      end

      # Different evidence document raises Conflict
      expect do
        PayrollFilingEvidenceRecorder.new(
          company: company,
          actor: actor,
          attributes: base_attrs,
          evidence_document: other_doc
        ).call
      end.to raise_error(PayrollFilingEvidenceRecorder::Conflict, /already used for different filing evidence/)
    end
  end
end
