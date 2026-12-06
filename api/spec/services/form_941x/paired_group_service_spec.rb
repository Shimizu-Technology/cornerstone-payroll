# frozen_string_literal: true

require "rails_helper"

RSpec.describe Form941x::PairedGroupService do
  include ActiveSupport::Testing::TimeHelpers

  let!(:organization) { create(:organization, status: "active") }
  let!(:company) { create(:company, organization: organization, name: "Island Marine Supply Co") }
  let!(:admin) { create(:user, role: :org_admin, organization: organization, company: company) }
  let(:paired_service) { described_class.new(actor: admin) }
  let(:correction_service) { Form941x::CorrectionService.new(actor: admin) }

  around { |example| travel_to(Time.utc(2026, 12, 10, 2, 0, 0)) { example.run } }

  before do
    ModuleSwitch.turn_on!(company, Form941xCorrection::SWITCH_KEY, actor: admin, expected_id: nil)
  end

  def accepted_original(tax_year: 2026, quarter: 3, submitted_at: Time.utc(2026, 10, 30, 2, 0, 0))
    PayrollFilingRecord.create!(
      company: company,
      filing_type: "federal_941",
      tax_year: tax_year,
      quarter: quarter,
      status: "accepted",
      submitted_at: submitted_at,
      confirmation_number: "MEF-941-Q#{quarter}-#{tax_year}",
      source_fingerprint: "a" * 64
    )
  end

  def filing_evidence_doc(name: "receipt.pdf")
    create(
      :client_document,
      company: company,
      uploaded_by: admin,
      category: "filing_evidence",
      visible_to_client: false,
      scan_status: "clean",
      file_name: name
    )
  end

  def prepare_ready!(correction)
    verified = correction_service.verify_baseline!(
      correction: correction,
      lock_version: correction.lock_version,
      expected_baseline_fingerprint: Form941x::CorrectionService.baseline_fingerprint(correction)
    )
    reviewed = correction_service.review!(correction: verified, lock_version: verified.lock_version)
    correction_service.mark_ready!(correction: reviewed, lock_version: reviewed.lock_version)
  end

  def submit_amendment!(correction:, original:, event_type: "submitted", filing_record_id: nil,
    expected_head_id: nil, expected_effective_baseline_id: nil, occurred_at: Time.current,
    correction_group_id: correction.correction_group_id, reference_number: "MEF-#{SecureRandom.hex(4)}")
    PayrollFilingEvidenceRecorder.new(
      company: company,
      actor: admin,
      evidence_document: filing_evidence_doc,
      attributes: {
        filing_type: "federal_941",
        tax_year: correction.tax_year,
        quarter: correction.quarter,
        filing_kind: "amendment",
        amendment_track: correction.amendment_track,
        filing_record_id: filing_record_id,
        expected_head_id: expected_head_id || original.id,
        expected_effective_baseline_id: expected_effective_baseline_id || original.id,
        correction_group_id: correction_group_id,
        correction_record_type: "Form941xCorrection",
        correction_record_id: correction.id,
        event_type: event_type,
        occurred_at: occurred_at.iso8601,
        reference_number: reference_number,
        preparer_name: "Staff Preparer",
        notes: "Form 941-X #{correction.amendment_track} #{event_type}",
        idempotency_key: SecureRandom.uuid
      }
    ).call
  end

  def record_outcome!(correction:, record:, original:, event_type:, occurred_at:, notes: "Agency outcome",
    expected_effective_baseline_id: nil, mef_rejection: nil)
    attrs = {
      filing_type: "federal_941",
      tax_year: correction.tax_year,
      quarter: correction.quarter,
      filing_kind: "amendment",
      amendment_track: correction.amendment_track,
      filing_record_id: record.id,
      expected_head_id: record.id,
      expected_effective_baseline_id: expected_effective_baseline_id || original.id,
      event_type: event_type,
      occurred_at: occurred_at.iso8601,
      reference_number: "IRS-OUT-#{SecureRandom.hex(4)}",
      preparer_name: "Staff Preparer",
      notes: notes,
      idempotency_key: SecureRandom.uuid
    }
    attrs[:mef_rejection] = mef_rejection if mef_rejection
    PayrollFilingEvidenceRecorder.new(
      company: company,
      actor: admin,
      evidence_document: filing_evidence_doc(name: "outcome.pdf"),
      attributes: attrs
    ).call
  end

  def ready_mixed_attributes(original:)
    {
      tax_year: 2026,
      quarter: 3,
      original_filing_record_id: original.id,
      discovery_date: "2026-11-15",
      expected_filing_date: "2026-12-15",
      amended_schedule_b: { depositor_schedule: "monthly" },
      cawr_w2_certification: {
        line_3_certified: true,
        w2_status: "w2_not_yet_filed",
        w2c_required: false,
        explanation: "Current-year 2026 Forms W-2 have not been filed yet."
      },
      part4_explanation: "Omitted bonus social security wages and overstated Medicare wages.",
      line_values: {
        "line_8_ss_wages" => { "corrected" => "110000.00", "previously_reported" => "100000.00" },
        "line_12_medicare_wages_tips" => { "corrected" => "95000.00", "previously_reported" => "100000.00" }
      },
      claim_attributes: {
        overreporting_recovery_kind: "paid_refund_or_credit",
        overpayment_paid_on: "2026-10-30",
        lookback_eligible_payment_total: "20000.00",
        part2_certifications: { line_5a_repaid_or_reimbursed: true }
      }
    }
  end

  describe "#create_paired_group!" do
    it "atomically creates paired Adjustment and Claim siblings with shared UUID group, mutual links, and audits" do
      original = accepted_original
      group = paired_service.create_paired_group!(company: company, attributes: ready_mixed_attributes(original: original))

      adjustment = group[:adjustment].reload
      claim = group[:claim].reload
      group_id = group[:correction_group_id]

      expect(group_id).to match(/\A[0-9a-f-]{36}\z/)
      expect(adjustment).to have_attributes(
        tax_year: 2026,
        quarter: 3,
        sequence_number: 1,
        process_type: "underreported",
        amendment_track: "adjustment",
        correction_group_id: group_id,
        paired_941x_correction_id: claim.id,
        original_filing_record_id: original.id,
        total_tax_correction: BigDecimal("1240.00"),
        status: "draft",
        irs_disposition: "pending"
      )
      expect(claim).to have_attributes(
        tax_year: 2026,
        quarter: 3,
        sequence_number: 2,
        process_type: "overreported_claim",
        amendment_track: "claim",
        correction_group_id: group_id,
        paired_941x_correction_id: adjustment.id,
        original_filing_record_id: original.id,
        total_tax_correction: BigDecimal("-145.00"),
        status: "draft",
        irs_disposition: "pending"
      )
      expect(AuditLog.where(action: "form_941x_corrections#create_paired_group", record_id: [ adjustment.id, claim.id ]).count).to eq(2)
    end

    it "supports external original proof carried across both paired siblings" do
      ext_doc = filing_evidence_doc(name: "external-941.pdf")
      group = paired_service.create_paired_group!(
        company: company,
        attributes: {
          tax_year: 2026,
          quarter: 2,
          external_original_document_id: ext_doc.id,
          external_original_reference: {
            original_filed_on: "2026-07-31",
            original_form_variant: "941",
            confirmation_number: "EXT-941-Q2",
            provider_label: "Prior Provider"
          },
          discovery_date: "2026-11-10",
          adjustment_attributes: {
            line_values: { "line_8_ss_wages" => { "corrected" => "10500.00", "previously_reported" => "10000.00" } }
          },
          claim_attributes: {
            overreporting_recovery_kind: "paid_refund_or_credit",
            line_values: { "line_12_medicare_wages_tips" => { "corrected" => "9000.00", "previously_reported" => "10000.00" } }
          }
        }
      )

      expect(ext_doc.reload.evidence_retained).to be(true)
      expect(group[:adjustment].external_original_document_id).to eq(ext_doc.id)
      expect(group[:claim].external_original_document_id).to eq(ext_doc.id)
    end

    it "refuses creation when either underreported or overreported side is missing or Claim violates Part 1 Line 2" do
      original = accepted_original

      expect do
        paired_service.create_paired_group!(
          company: company,
          attributes: ready_mixed_attributes(original: original).merge(
            line_values: { "line_8_ss_wages" => { "corrected" => "110000.00", "previously_reported" => "100000.00" } }
          )
        )
      end.to raise_error(Form941x::CorrectionService::ValidationError, /overreported \(negative\) line/)

      expect do
        paired_service.create_paired_group!(
          company: company,
          attributes: ready_mixed_attributes(original: original).merge(
            line_values: { "line_12_medicare_wages_tips" => { "corrected" => "95000.00", "previously_reported" => "100000.00" } }
          )
        )
      end.to raise_error(Form941x::CorrectionService::ValidationError, /underreported \(positive\) line/)

      # Prohibited actually-withheld Additional Medicare on Claim sibling is refused (Part 1 Line 2)
      expect do
        paired_service.create_paired_group!(
          company: company,
          attributes: ready_mixed_attributes(original: original).merge(
            line_values: {
              "line_8_ss_wages" => { "corrected" => "110000.00", "previously_reported" => "100000.00" },
              "line_13_additional_medicare_wages" => {
                "corrected" => "0.00",
                "previously_reported" => "50000.00",
                "withholding_error_kind" => "actually_withheld"
              }
            }
          )
        )
      end.to raise_error(Form941x::CorrectionService::ValidationError, /Part 1 Line 2.*Additional Medicare Tax/)
      expect(Form941xCorrection.count).to eq(0)
    end

    it "refuses creation when an unrelated pending Form 941-X already holds the quarter" do
      original = accepted_original
      correction_service.create!(
        company: company,
        attributes: {
          tax_year: 2026,
          quarter: 3,
          process_type: "underreported",
          original_filing_record_id: original.id,
          line_values: { "line_8_ss_wages" => { "corrected" => "10500.00", "previously_reported" => "10000.00" } }
        }
      )

      expect do
        paired_service.create_paired_group!(company: company, attributes: ready_mixed_attributes(original: original))
      end.to raise_error(Form941x::CorrectionService::Conflict, /already pending IRS disposition/)
    end

    it "never lets paired Claim credit satisfy Adjustment full-payment requirement even when Claim refund exceeds Adjustment balance due" do
      original = accepted_original
      group = paired_service.create_paired_group!(
        company: company,
        attributes: ready_mixed_attributes(original: original).merge(
          line_values: {
            "line_8_ss_wages" => { "corrected" => "101000.00", "previously_reported" => "100000.00" }, # +$124.00 due
            "line_12_medicare_wages_tips" => { "corrected" => "50000.00", "previously_reported" => "100000.00" } # -$1,450.00 refund!
          }
        )
      )
      adjustment = group[:adjustment].reload
      claim = group[:claim].reload
      expect(claim.total_tax_correction.abs).to be > adjustment.total_tax_correction

      statute = Form941x::CorrectionService.statute_for(adjustment)
      expect(statute.paired_claim_credit_prohibited).to be(true)
      expect(statute.paired_claim_credit_notice).to eq(Form941x::StatuteEngine::PAIRED_CLAIM_CREDIT_PROHIBITED_NOTICE)
      expect(statute.interest_free_eligible).to be(false)
      payment_check = statute.interest_free_checks.find { |check| check[:key] == "full_payment_by_filing" }
      expect(payment_check[:status]).to eq("fail")

      expect do
        correction_service.update!(
          correction: adjustment,
          attributes: {
            lock_version: adjustment.lock_version,
            underpayment_paid_on: "2026-12-10",
            underpayment_payment_reference: "Offset by paired Claim credit"
          }
        )
      end.to raise_error(Form941x::CorrectionService::ValidationError, /prohibit applying a paired Form 941-X Claim credit/)

      paid = correction_service.update!(
        correction: adjustment.reload,
        attributes: {
          lock_version: adjustment.lock_version,
          underpayment_paid_on: "2026-12-10",
          underpayment_payment_reference: "EFTPS-2026-884422"
        }
      )
      expect(Form941x::CorrectionService.statute_for(paid).interest_free_eligible).to be(true)
    end

    it "does not apply the paired-claim-credit payment reference check to an unpaired underreported correction" do
      original = accepted_original
      unpaired = correction_service.create!(
        company: company,
        attributes: {
          tax_year: 2026,
          quarter: 3,
          process_type: "underreported",
          original_filing_record_id: original.id,
          discovery_date: "2026-11-15",
          expected_filing_date: "2026-12-10",
          amended_schedule_b: { depositor_schedule: "monthly" },
          cawr_w2_certification: {
            line_3_certified: true,
            w2_status: "w2_not_yet_filed",
            w2c_required: false,
            explanation: "Current-year 2026 Forms W-2 have not been filed yet."
          },
          underpayment_paid_on: "2026-12-10",
          underpayment_payment_reference: "EFTPS claim credit memo 1234",
          line_values: { "line_8_ss_wages" => { "corrected" => "101000.00", "previously_reported" => "100000.00" } }
        }
      )
      expect(unpaired.underpayment_payment_reference).to eq("EFTPS claim credit memo 1234")
    end
  end

  describe "#split_into_paired_group!" do
    it "splits an existing never-submitted draft into a paired group carrying over external proof" do
      draft = correction_service.create!(
        company: company,
        attributes: {
          tax_year: 2026,
          quarter: 3,
          process_type: "underreported",
          discovery_date: "2026-11-15",
          part4_explanation: "Omitted wages.",
          line_values: { "line_8_ss_wages" => { "corrected" => "10500.00", "previously_reported" => "10000.00" } }
        }
      )
      ext_doc = filing_evidence_doc(name: "original-941.pdf")
      draft = correction_service.attach_evidence!(
        correction: draft,
        field: "external_original",
        lock_version: draft.lock_version,
        client_document_id: ext_doc.id,
        external_original_reference: { original_filed_on: "2026-10-30", original_form_variant: "941" }
      )

      group = paired_service.split_into_paired_group!(
        correction: draft,
        lock_version: draft.lock_version,
        attributes: {
          claim_attributes: {
            overreporting_recovery_kind: "paid_refund_or_credit",
            overpayment_paid_on: "2026-10-30",
            lookback_eligible_payment_total: "5000.00",
            line_values: { "line_12_medicare_wages_tips" => { "corrected" => "9000.00", "previously_reported" => "10000.00" } }
          }
        }
      )

      adjustment = group[:adjustment].reload
      claim = group[:claim].reload
      expect(adjustment.id).to eq(draft.id)
      expect(adjustment.correction_group_id).to eq(group[:correction_group_id])
      expect(claim.correction_group_id).to eq(group[:correction_group_id])
      expect(adjustment.paired_941x_correction_id).to eq(claim.id)
      expect(claim.paired_941x_correction_id).to eq(adjustment.id)
      expect(claim.external_original_document_id).to eq(ext_doc.id)
      expect(claim.external_original_reference).to eq(draft.external_original_reference)
      expect(AuditLog.where(action: "form_941x_corrections#split_into_paired_group", record_id: [ adjustment.id, claim.id ]).count).to eq(2)
    end

    it "refuses splitting with a stale lock_version or after review/pairing" do
      original = accepted_original
      draft = correction_service.create!(
        company: company,
        attributes: {
          tax_year: 2026,
          quarter: 3,
          process_type: "underreported",
          original_filing_record_id: original.id,
          line_values: { "line_8_ss_wages" => { "corrected" => "10500.00", "previously_reported" => "10000.00" } }
        }
      )

      expect do
        paired_service.split_into_paired_group!(
          correction: draft,
          lock_version: draft.lock_version + 1,
          attributes: {
            claim_attributes: {
              line_values: { "line_12_medicare_wages_tips" => { "corrected" => "9000.00", "previously_reported" => "10000.00" } }
            }
          }
        )
      end.to raise_error(ActiveRecord::StaleObjectError)

      group = paired_service.split_into_paired_group!(
        correction: draft,
        lock_version: draft.lock_version,
        attributes: {
          claim_attributes: {
            line_values: { "line_12_medicare_wages_tips" => { "corrected" => "9000.00", "previously_reported" => "10000.00" } }
          }
        }
      )

      expect do
        paired_service.split_into_paired_group!(
          correction: group[:adjustment].reload,
          lock_version: group[:adjustment].reload.lock_version,
          attributes: {
            claim_attributes: {
              line_values: { "line_12_medicare_wages_tips" => { "corrected" => "8000.00", "previously_reported" => "10000.00" } }
            }
          }
        )
      end.to raise_error(Form941x::CorrectionService::ValidationError, /already part of a paired correction group/)
    end
  end

  describe "local void of one paired sibling" do
    it "clears paired_941x_correction_id on both rows while keeping the surviving sibling holding the quarter" do
      original = accepted_original
      group = paired_service.create_paired_group!(company: company, attributes: ready_mixed_attributes(original: original))
      adjustment = group[:adjustment].reload
      claim = group[:claim].reload

      voided = correction_service.void!(correction: claim, lock_version: claim.lock_version, reason: "Claim dropped before filing")

      expect(voided).to have_attributes(
        status: "voided",
        irs_disposition: "abandoned_unfiled",
        paired_941x_correction_id: nil,
        correction_group_id: group[:correction_group_id]
      )
      expect(voided.irs_disposition_metadata).to include(
        "source" => "local_void",
        "former_paired_941x_correction_id" => adjustment.id,
        "correction_group_id" => group[:correction_group_id]
      )
      expect(adjustment.reload).to have_attributes(
        paired_941x_correction_id: nil,
        correction_group_id: group[:correction_group_id],
        irs_disposition: "pending"
      )

      # Unrelated 3rd correction is still blocked because surviving Adjustment holds the quarter
      expect do
        correction_service.create!(
          company: company,
          attributes: {
            tax_year: 2026,
            quarter: 3,
            process_type: "overreported_claim",
            overreporting_recovery_kind: "paid_refund_or_credit",
            original_filing_record_id: original.id,
            line_values: { "line_12_medicare_wages_tips" => { "corrected" => "90000.00", "previously_reported" => "100000.00" } }
          }
        )
      end.to raise_error(Form941x::CorrectionService::Conflict, /already pending IRS disposition/)
    end
  end

  describe "independent lifecycle, concurrent submission, quarter hold & attempt-bound MeF rejection guard" do
    it "runs Adjustment and Claim tracks concurrently through submission, rejection retry, acceptance, and enforces quarter hold until both settle" do
      original = accepted_original
      group = paired_service.create_paired_group!(company: company, attributes: ready_mixed_attributes(original: original))
      adjustment = prepare_ready!(group[:adjustment].reload)
      claim = prepare_ready!(group[:claim].reload)

      # Submit Claim FIRST, then Adjustment concurrently (different amendment tracks!)
      claim_sub_1 = submit_amendment!(correction: claim, original: original, occurred_at: Time.utc(2026, 12, 10, 1, 0, 0))
      adj_sub_1 = submit_amendment!(correction: adjustment, original: original, occurred_at: Time.utc(2026, 12, 10, 1, 5, 0))

      expect(claim_sub_1.payroll_filing_record.correction_group_id).to eq(group[:correction_group_id])
      expect(adj_sub_1.payroll_filing_record.correction_group_id).to eq(group[:correction_group_id])
      expect(claim.reload.status).to eq("filed")
      expect(adjustment.reload.status).to eq("filed")

      # Reject Claim #1 with confirmed MeF processing rejection, reopen, mark ready, and resubmit Claim #2
      record_outcome!(
        correction: claim,
        record: claim_sub_1.payroll_filing_record,
        original: original,
        event_type: "rejected",
        occurred_at: Time.utc(2026, 12, 10, 1, 10, 0),
        notes: "MeF schema validation failure",
        mef_rejection: {
          mef_processing_rejection: true,
          mef_submission_id: "MEF-CLM-001",
          rejected_at: "2026-12-10T01:10:00Z",
          reject_codes: [ "F941X-001" ]
        }
      )
      reopened_claim = correction_service.reopen_after_rejection!(correction: claim.reload, lock_version: claim.lock_version)
      ready_claim = prepare_ready!(reopened_claim)
      claim_sub_2 = submit_amendment!(
        correction: ready_claim,
        original: original,
        event_type: "resubmitted",
        filing_record_id: claim_sub_1.payroll_filing_record.id,
        expected_head_id: claim_sub_1.payroll_filing_record.id,
        occurred_at: Time.utc(2026, 12, 10, 1, 20, 0)
      )

      # Both Adjustment #1 and Claim #2 receive MeF acceptance
      record_outcome!(
        correction: adjustment,
        record: adj_sub_1.payroll_filing_record,
        original: original,
        event_type: "accepted",
        occurred_at: Time.utc(2026, 12, 10, 1, 25, 0)
      )
      record_outcome!(
        correction: ready_claim.reload,
        record: claim_sub_2.payroll_filing_record,
        original: original,
        event_type: "accepted",
        occurred_at: Time.utc(2026, 12, 10, 1, 30, 0)
      )

      # Prior rejected attempt #1 AND accepted attempt #2 are BOTH preserved on Claim
      claim_attempts = Form941x::SubmissionAttempts.for(ready_claim.reload)
      expect(claim_attempts.map(&:id)).to eq([ claim_sub_1.payroll_filing_record.id, claim_sub_2.payroll_filing_record.id ])
      expect(claim_attempts.map(&:status)).to eq(%w[rejected accepted])

      # Even after BOTH PayrollFilingRecords are accepted, quarter hold stays locked!
      expect do
        correction_service.create!(
          company: company,
          attributes: {
            tax_year: 2026,
            quarter: 3,
            process_type: "underreported",
            original_filing_record_id: original.id,
            line_values: { "line_8_ss_wages" => { "corrected" => "111000.00", "previously_reported" => "100000.00" } }
          }
        )
      end.to raise_error(Form941x::CorrectionService::Conflict, /already pending IRS disposition/)

      # Settle Adjustment only — quarter hold STILL stays locked while Claim is pending!
      correction_service.record_disposition!(
        correction: adjustment.reload,
        lock_version: adjustment.lock_version,
        disposition: "applied_as_filed",
        reference: "IRS Transcript Q3-ADJ",
        note: "IRS applied Adjustment as filed."
      )
      expect do
        correction_service.create!(
          company: company,
          attributes: {
            tax_year: 2026,
            quarter: 3,
            process_type: "underreported",
            original_filing_record_id: original.id,
            line_values: { "line_8_ss_wages" => { "corrected" => "111000.00", "previously_reported" => "110000.00" } }
          }
        )
      end.to raise_error(Form941x::CorrectionService::Conflict, /already pending IRS disposition/)

      # Settle Claim — NOW both siblings are terminal, so a 3rd Form 941-X can enter the quarter
      correction_service.record_disposition!(
        correction: ready_claim.reload,
        lock_version: ready_claim.lock_version,
        disposition: "applied_as_filed",
        reference: "IRS Transcript Q3-CLM",
        note: "IRS allowed Claim as filed."
      )
      third = correction_service.create!(
        company: company,
        attributes: {
          tax_year: 2026,
          quarter: 3,
          process_type: "underreported",
          original_filing_record_id: original.id,
          line_values: { "line_8_ss_wages" => { "corrected" => "112000.00", "previously_reported" => "110000.00" } }
        }
      )
      expect(third.sequence_number).to eq(3)
    end

    it "refuses abandoned_unfiled when attempt #1 lacked confirmed MeF processing rejection even if duplicate attempt #2 was MeF-rejected" do
      original = accepted_original
      group = paired_service.create_paired_group!(company: company, attributes: ready_mixed_attributes(original: original))
      adjustment = prepare_ready!(group[:adjustment].reload)
      claim = prepare_ready!(group[:claim].reload)

      # Attempt #1 transmitted and rejected WITHOUT confirmed unfiled MeF processing rejection proof
      attempt_1 = submit_amendment!(correction: adjustment, original: original, occurred_at: Time.utc(2026, 12, 10, 1, 0, 0))
      record_outcome!(
        correction: adjustment,
        record: attempt_1.payroll_filing_record,
        original: original,
        event_type: "rejected",
        occurred_at: Time.utc(2026, 12, 10, 1, 5, 0),
        notes: "Ambiguous transmission error; no MeF unfiled rejection proof"
      )

      # Later duplicate Attempt #2 receives confirmed MeF processing rejection
      attempt_2 = submit_amendment!(
        correction: adjustment.reload,
        original: original,
        event_type: "resubmitted",
        filing_record_id: attempt_1.payroll_filing_record.id,
        expected_head_id: attempt_1.payroll_filing_record.id,
        occurred_at: Time.utc(2026, 12, 10, 1, 10, 0)
      )
      record_outcome!(
        correction: adjustment.reload,
        record: attempt_2.payroll_filing_record,
        original: original,
        event_type: "rejected",
        occurred_at: Time.utc(2026, 12, 10, 1, 15, 0),
        notes: "Duplicate submission rejected by MeF",
        mef_rejection: {
          mef_processing_rejection: true,
          mef_submission_id: "MEF-DUP-002",
          rejected_at: "2026-12-10T01:15:00Z",
          reject_codes: [ "R0000-902" ]
        }
      )

      # Settle paired Claim so only Adjustment is holding the quarter
      claim_sub = submit_amendment!(correction: claim, original: original, occurred_at: Time.utc(2026, 12, 10, 1, 16, 0))
      record_outcome!(
        correction: claim.reload,
        record: claim_sub.payroll_filing_record,
        original: original,
        event_type: "accepted",
        occurred_at: Time.utc(2026, 12, 10, 1, 17, 0)
      )
      correction_service.record_disposition!(
        correction: claim.reload,
        lock_version: claim.lock_version,
        disposition: "applied_as_filed",
        reference: "IRS-CLM-OK",
        note: "Claim allowed"
      )

      # CRITICAL GUARD: abandoned_unfiled MUST be refused because attempt #1 lacked confirmed MeF rejection
      expect do
        correction_service.record_disposition!(
          correction: adjustment.reload,
          lock_version: adjustment.lock_version,
          disposition: "abandoned_unfiled",
          reference: "MEF-DUP-002",
          note: "Attempt 2 rejected as duplicate",
          unfiled_confirmation: true
        )
      end.to raise_error(Form941x::CorrectionService::ValidationError, /withdrawn_or_resolved/)

      # Quarter hold MUST remain locked (3rd Form 941-X blocked)
      expect(adjustment.reload.irs_disposition).to eq("pending")
      expect do
        correction_service.create!(
          company: company,
          attributes: {
            tax_year: 2026,
            quarter: 3,
            process_type: "underreported",
            original_filing_record_id: original.id,
            line_values: { "line_8_ss_wages" => { "corrected" => "101000.00", "previously_reported" => "100000.00" } }
          }
        )
      end.to raise_error(Form941x::CorrectionService::Conflict, /already pending IRS disposition/)

      # Releasing the hold requires withdrawn_or_resolved with verified IRS withdrawal/resolution proof
      resolved = correction_service.record_disposition!(
        correction: adjustment.reload,
        lock_version: adjustment.lock_version,
        disposition: "withdrawn_or_resolved",
        reference: "IRS-WITHDRAW-2026-12",
        note: "Confirmed via IRS account transcript that no assessment posted and withdrawal was recorded."
      )
      expect(resolved.irs_disposition).to eq("withdrawn_or_resolved")
      expect(resolved.verified_applied_deltas).to eq({})

      third = correction_service.create!(
        company: company,
        attributes: {
          tax_year: 2026,
          quarter: 3,
          process_type: "underreported",
          original_filing_record_id: original.id,
          line_values: { "line_8_ss_wages" => { "corrected" => "101000.00", "previously_reported" => "100000.00" } }
        }
      )
      expect(third.sequence_number).to eq(3)
    end

    it "refuses abandoned_unfiled when attempt #1 remained submitted/accepted and a later duplicate attempt #2 was MeF-rejected" do
      original = accepted_original
      group = paired_service.create_paired_group!(company: company, attributes: ready_mixed_attributes(original: original))
      adjustment = prepare_ready!(group[:adjustment].reload)

      attempt_1 = submit_amendment!(correction: adjustment, original: original, occurred_at: Time.utc(2026, 12, 10, 1, 0, 0))
      record_outcome!(
        correction: adjustment.reload,
        record: attempt_1.payroll_filing_record,
        original: original,
        event_type: "accepted",
        occurred_at: Time.utc(2026, 12, 10, 1, 5, 0)
      )

      # Synthesize a later duplicate attempt #2 bound to this correction that got MeF-rejected
      attempt_2_record = PayrollFilingRecord.create!(
        company: company,
        filing_type: "federal_941",
        tax_year: 2026,
        quarter: 3,
        agency: "",
        filing_kind: "amendment",
        sequence_number: 2,
        amendment_track: "adjustment",
        lineage_preserved: true,
        supersedes_filing_record: attempt_1.payroll_filing_record,
        effective_baseline_filing_record: attempt_1.payroll_filing_record,
        correction_group_id: group[:correction_group_id],
        status: "rejected",
        submitted_at: Time.utc(2026, 12, 10, 1, 10, 0),
        resolved_at: Time.utc(2026, 12, 10, 1, 15, 0),
        confirmation_number: "MEF-DUP-002",
        source_fingerprint: "b" * 64
      )
      PayrollFilingEvent.create!(
        payroll_filing_record: attempt_2_record,
        company: company,
        recorded_by: admin,
        evidence_document: filing_evidence_doc,
        event_type: "submitted",
        from_status: nil,
        to_status: "submitted",
        occurred_at: Time.utc(2026, 12, 10, 1, 10, 0),
        reference_number: "MEF-DUP-002",
        preparer_name: "Staff Preparer",
        source_fingerprint: "b" * 64,
        correction_record_type: "Form941xCorrection",
        correction_record_id: adjustment.id,
        idempotency_key: SecureRandom.uuid
      )
      PayrollFilingEvent.create!(
        payroll_filing_record: attempt_2_record,
        company: company,
        recorded_by: admin,
        evidence_document: filing_evidence_doc,
        event_type: "rejected",
        from_status: "submitted",
        to_status: "rejected",
        occurred_at: Time.utc(2026, 12, 10, 1, 15, 0),
        reference_number: "MEF-DUP-REJ",
        preparer_name: "Staff Preparer",
        source_fingerprint: "b" * 64,
        source_snapshot: {
          "mef_rejection" => {
            "mef_processing_rejection" => true,
            "mef_submission_id" => "MEF-DUP-002",
            "rejected_at" => "2026-12-10T01:15:00Z",
            "reject_codes" => [ "R0000-902" ],
            "filing_record_id" => attempt_2_record.id
          }
        },
        idempotency_key: SecureRandom.uuid
      )
      adjustment.update_columns(amendment_filing_record_id: attempt_2_record.id)

      expect do
        correction_service.record_disposition!(
          correction: adjustment.reload,
          lock_version: adjustment.lock_version,
          disposition: "abandoned_unfiled",
          reference: "MEF-DUP-002",
          note: "Duplicate attempt rejected",
          unfiled_confirmation: true
        )
      end.to raise_error(Form941x::CorrectionService::ValidationError, /withdrawn_or_resolved/)
    end

    it "allows abandoned_unfiled and records exact attempt_ids, mef_submission_ids, and reject_codes when EVERY attempt has confirmed MeF rejection" do
      original = accepted_original
      group = paired_service.create_paired_group!(company: company, attributes: ready_mixed_attributes(original: original))
      adjustment = prepare_ready!(group[:adjustment].reload)

      attempt_1 = submit_amendment!(correction: adjustment, original: original, occurred_at: Time.utc(2026, 12, 10, 1, 0, 0))
      record_outcome!(
        correction: adjustment.reload,
        record: attempt_1.payroll_filing_record,
        original: original,
        event_type: "rejected",
        occurred_at: Time.utc(2026, 12, 10, 1, 5, 0),
        notes: "MeF schema error on attempt 1",
        mef_rejection: {
          mef_processing_rejection: true,
          mef_submission_id: "MEF-SUB-001",
          rejected_at: "2026-12-10T01:05:00Z",
          reject_codes: [ "F941X-001" ]
        }
      )
      attempt_2 = submit_amendment!(
        correction: adjustment.reload,
        original: original,
        event_type: "resubmitted",
        filing_record_id: attempt_1.payroll_filing_record.id,
        expected_head_id: attempt_1.payroll_filing_record.id,
        occurred_at: Time.utc(2026, 12, 10, 1, 10, 0)
      )
      record_outcome!(
        correction: adjustment.reload,
        record: attempt_2.payroll_filing_record,
        original: original,
        event_type: "rejected",
        occurred_at: Time.utc(2026, 12, 10, 1, 15, 0),
        notes: "MeF business rule error on attempt 2",
        mef_rejection: {
          mef_processing_rejection: true,
          mef_submission_id: "MEF-SUB-002",
          rejected_at: "2026-12-10T01:15:00Z",
          reject_codes: [ "F941X-009" ]
        }
      )

      abandoned = correction_service.record_disposition!(
        correction: adjustment.reload,
        lock_version: adjustment.lock_version,
        disposition: "abandoned_unfiled",
        reference: "MEF-SUB-001 / MEF-SUB-002",
        note: "Both MeF attempts were rejected as unfiled per IRS Pub. 4163 §3.19.",
        unfiled_confirmation: true
      )
      expect(abandoned.irs_disposition).to eq("abandoned_unfiled")
      expect(abandoned.verified_applied_deltas).to eq({})
      expect(abandoned.irs_disposition_metadata).to include(
        "unfiled_confirmation" => true,
        "attempt_ids" => [ attempt_1.payroll_filing_record.id, attempt_2.payroll_filing_record.id ],
        "mef_submission_ids" => %w[MEF-SUB-001 MEF-SUB-002],
        "reject_codes" => %w[F941X-001 F941X-009]
      )
    end
  end
end
