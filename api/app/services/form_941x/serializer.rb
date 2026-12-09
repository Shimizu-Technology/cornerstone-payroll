# frozen_string_literal: true

module Form941x
  # Staff-only JSON for Form 941-X corrections. Recorded corrections, their
  # evidence, and replaced proof history stay readable after switch-off.
  module Serializer
    module_function

    def summary(correction)
      {
        id: correction.id,
        label: correction.label,
        tax_year: correction.tax_year,
        quarter: correction.quarter,
        sequence_number: correction.sequence_number,
        process_type: correction.process_type,
        amendment_track: correction.amendment_track,
        status: correction.status,
        irs_disposition: correction.irs_disposition,
        total_tax_correction: Calculator.format_money(correction.total_tax_correction),
        manual_cpa_review_required: correction.manual_cpa_review_required,
        holds_quarter: correction.pending_irs_disposition?,
        correction_group_id: correction.correction_group_id,
        paired_941x_correction_id: correction.paired_941x_correction_id,
        linked_agency_notices: linked_agency_notices(correction),
        lock_version: correction.lock_version,
        updated_at: correction.updated_at&.iso8601
      }
    end

    def detail(correction, switch_on:, can_write:, can_mark_ready:)
      readiness = CorrectionService.readiness(correction)
      result = readiness.fetch(:result)
      statute = readiness.fetch(:statute)
      schedule_b = readiness.fetch(:schedule_b)
      certifications = readiness.fetch(:certifications)
      history = CorrectionService.evidence_history(correction)
      document_ids = ([ correction.external_original_document_id, correction.statute_extension_document_id ] +
        history.flat_map { |entry| [ entry["previous_document_id"], entry["new_document_id"] ] }).compact.uniq
      documents = ClientDocument.where(company_id: correction.company_id, id: document_ids).index_by(&:id)
      writable = switch_on && can_write
      attempts = SubmissionAttempts.for(correction)
      partner = paired_sibling_record(correction)

      summary(correction).merge(
        paired_sibling: partner && paired_sibling_payload(partner),
        quarter_hold_status: quarter_hold_status_payload(correction),
        paired_claim_credit_prohibited: statute.paired_claim_credit_prohibited == true,
        paired_claim_credit_notice: statute.paired_claim_credit_notice,
        submission_attempts: attempts.map(&:payload),
        abandoned_unfiled_eligibility: SubmissionAttempts.abandoned_unfiled_eligibility(correction, attempts: attempts),
        includes_us_fit_withholding: correction.includes_us_fit_withholding,
        irc_3509_applicable: correction.irc_3509_applicable,
        line_values: correction.line_values.to_h.except("baseline"),
        baseline: baseline_payload(correction),
        overreporting_recovery_kind: correction.overreporting_recovery_kind,
        unpaid_assessment_reference: correction.unpaid_assessment_reference,
        prior_claim_for_same_overpayment: correction.prior_claim_for_same_overpayment,
        prior_claim_reference: correction.prior_claim_reference,
        overpayment_category_key: correction.overpayment_category_key,
        distinct_overpayment_note: correction.distinct_overpayment_note,
        irs_adjustment_impermissible_notice: correction.irs_adjustment_impermissible_notice,
        irs_impermissible_notice_reference: correction.irs_impermissible_notice_reference,
        discovery_date: correction.discovery_date&.iso8601,
        expected_filing_date: correction.expected_filing_date&.iso8601,
        overpayment_paid_on: correction.overpayment_paid_on&.iso8601,
        lookback_eligible_payment_total: money_or_nil(correction.lookback_eligible_payment_total),
        underpayment_paid_on: correction.underpayment_paid_on&.iso8601,
        underpayment_payment_reference: correction.underpayment_payment_reference,
        interest_free_exclusion_reason: correction.interest_free_exclusion_reason,
        qualifying_postmark_proof: correction.qualifying_postmark_proof,
        has_statute_consent_agreement: correction.has_statute_consent_agreement,
        consent_executed_on: correction.consent_executed_on&.iso8601,
        consent_assessment_expires_on: correction.consent_assessment_expires_on&.iso8601,
        consent_refund_expires_on: correction.consent_refund_expires_on&.iso8601,
        statute_extension_recoverable_cap: money_or_nil(correction.statute_extension_recoverable_cap),
        stored_statute_dates: {
          three_year_expires_on: correction.three_year_expires_on&.iso8601,
          two_year_payment_expires_on: correction.two_year_payment_expires_on&.iso8601,
          refund_statute_expires_on: correction.refund_statute_expires_on&.iso8601,
          assessment_statute_expires_on: correction.assessment_statute_expires_on&.iso8601
        },
        statute_evaluation: statute.payload,
        schedule_b_mode: correction.schedule_b_mode,
        amended_schedule_b: correction.amended_schedule_b,
        schedule_b_evaluation: schedule_b.payload,
        part2_certifications: redact_hash_strings(correction.part2_certifications.to_h),
        cawr_w2_certification: redact_hash_strings(correction.cawr_w2_certification.to_h),
        cawr_comparison: certifications.cawr_comparison,
        includes_employee_share: certifications.includes_employee_share,
        within_protective_claim_window: certifications.within_protective_claim_window,
        linked_w2c_batch_id: correction.linked_w2c_batch_id,
        inputs_fingerprint: correction.inputs_fingerprint,
        part4_explanation: W2c::Fields.redact_ssn_text(correction.part4_explanation),
        original_filing_record_id: correction.original_filing_record_id,
        amendment_filing_record_id: correction.amendment_filing_record_id,
        filing_submission: filing_submission_payload(correction, writable: writable, can_write: can_write),
        external_original_reference: correction.external_original_reference,
        effective_original_form_variant: CorrectionService.original_form_variant(correction),
        statute_extension_authority: correction.statute_extension_authority,
        manual_cpa_review_reasons: correction.manual_cpa_review_reasons,
        verified_applied_deltas: correction.verified_applied_deltas,
        irs_disposition_metadata: correction.irs_disposition_metadata,
        irs_disposition_recorded_at: correction.irs_disposition_recorded_at&.iso8601,
        irs_disposition_recorded_by_name: correction.irs_disposition_recorded_by&.name,
        prepared_by_name: correction.prepared_by&.name,
        reviewed_by_name: correction.reviewed_by&.name,
        reviewed_at: correction.reviewed_at&.iso8601,
        readiness_blockers: readiness.fetch(:blockers),
        warnings: (result.warnings + statute.warnings + schedule_b.warnings + certifications.warnings).uniq,
        evidence: {
          external_original: document_payload(documents[correction.external_original_document_id]),
          statute_extension: document_payload(documents[correction.statute_extension_document_id]),
          history: history.map do |entry|
            entry.merge(
              "previous_document" => document_payload(documents[entry["previous_document_id"]]),
              "new_document" => document_payload(documents[entry["new_document_id"]])
            )
          end
        },
        permissions: {
          can_edit: writable && correction.editable?,
          can_verify_baseline: writable && correction.editable?,
          can_review: writable && correction.status == "draft" && correction.editable?,
          can_mark_ready: writable && can_mark_ready && correction.status == "reviewed" && correction.editable? &&
            !correction.manual_cpa_review_required?,
          can_reopen_after_rejection: writable && correction.reopenable_after_rejection?,
          can_void: writable && correction.locally_voidable?,
          can_record_disposition: can_write && correction.disposition_recordable?,
          can_attach_evidence: writable && correction.editable?,
          can_split_into_paired_group: writable && correction.status == "draft" && !correction.submitted_to_irs? &&
            correction.pending_irs_disposition? && correction.paired_941x_correction_id.nil? &&
            correction.correction_group_id.nil?,
          can_download_worksheet_pdf: true
        }
      )
    end

    # pending_verification_lines are the Column 2 amounts the fingerprint
    # covers, so staff see exactly what Verify Column 2 would freeze, even
    # when a sibling settled after this correction's Column 2 was saved.
    def baseline_payload(correction)
      frozen = BaselineResolver.frozen(correction)
      live = BaselineResolver.new(correction).call(include_own_entries: true)
      own_lines = correction.line_values.to_h.slice(*Calculator::LINE_KEYS)
      pending = correction.editable? ? live.previously_reported.slice(*own_lines.keys) : {}
      {
        verified: correction.baseline_verified_at.present?,
        verified_at: correction.baseline_verified_at&.iso8601,
        verified_by_name: correction.baseline_verified_by&.name,
        stale: BaselineResolver.new(correction).stale?,
        previously_reported: frozen&.previously_reported || {},
        applied_correction_ids: frozen&.applied&.keys || [],
        pending_verification_lines: pending,
        stored_column2_differs_from_live_baseline: pending.any? do |key, amount|
          Calculator.money(amount) != Calculator.money(own_lines.dig(key, "previously_reported"))
        end,
        # Sent back as expected_baseline_fingerprint on Verify Column 2.
        fingerprint: live.fingerprint
      }
    end

    def original_filing_record(record)
      {
        id: record.id,
        tax_year: record.tax_year,
        quarter: record.quarter,
        status: record.status,
        confirmation_number: W2c::Fields.redact_ssn_text(record.confirmation_number),
        submitted_at: record.submitted_at&.iso8601
      }
    end

    def w2c_batch_option(batch)
      totals = W2c::W3cTotals.call(batch.items.to_a)
      {
        id: batch.id,
        display_name: batch.display_name,
        tax_year: batch.tax_year,
        sequence_number: batch.sequence_number,
        status: batch.status,
        target_agencies: Array(batch.target_agencies),
        employee_count: totals[:employee_count],
        fica_deltas: Form941x::CertificationsValidator::FICA_COMPARISON_LABELS.keys.index_with do |field|
          totals.dig(:boxes, field, :difference) || "0.00"
        end
      }
    end

    def filing_submission_payload(correction, writable:, can_write:)
      records = PayrollFilingRecord.where(
        company_id: correction.company_id,
        filing_type: "federal_941",
        tax_year: correction.tax_year,
        quarter: correction.quarter,
        agency: ""
      ).order(:id).to_a
      chain = PayrollFilingRecord.amendment_chain_state(records: records, amendment_track: correction.amendment_track)
      linked = records.find { |row| row.id == correction.amendment_filing_record_id } || correction.amendment_filing_record
      ready_shape = correction.pending_irs_disposition? && !correction.manual_cpa_review_required? &&
        correction.baseline_verified_at.present? && correction.inputs_fingerprint.present? &&
        correction.compute_inputs_fingerprint == correction.inputs_fingerprint

      {
        amendment_filing_record: linked && amendment_filing_record_payload(linked),
        chain_head_id: chain[:chain_head]&.id,
        effective_baseline_id: chain[:effective_baseline]&.id,
        next_sequence_number: chain[:amendments].map(&:sequence_number).max.to_i + 1,
        in_flight_amendment_id: chain[:in_flight_amendment]&.id,
        can_submit: writable && ready_shape && correction.status == "ready_to_file" &&
          linked.nil? && chain[:in_flight_amendment].nil? &&
          !(chain[:chain_head]&.amendment? && chain[:chain_head]&.status == "rejected"),
        can_resubmit: writable && ready_shape && correction.status.in?(%w[ready_to_file filed]) &&
          linked&.status == "rejected" && chain[:chain_head]&.id == linked.id && chain[:in_flight_amendment].nil?,
        can_reopen_after_rejection: writable && correction.reopenable_after_rejection?,
        can_record_outcome: can_write && linked&.status == "submitted" && chain[:chain_head]&.id == linked.id
      }
    end

    def amendment_filing_record_payload(record)
      proof_doc = latest_filing_proof_document(record)
      {
        id: record.id,
        sequence_number: record.sequence_number,
        amendment_track: record.amendment_track,
        correction_group_id: record.correction_group_id,
        status: record.status,
        confirmation_number: W2c::Fields.redact_ssn_text(record.confirmation_number),
        submitted_at: record.submitted_at&.iso8601,
        resolved_at: record.resolved_at&.iso8601,
        proof_document_id: proof_doc&.id,
        proof_filename: proof_doc && W2c::Fields.redact_ssn_text(proof_doc.file_name)
      }
    end

    def latest_filing_proof_document(record)
      events = if record.association(:events).loaded?
        record.events.select { |ev| ev.evidence_document_id.present? }.sort_by { |ev| [ ev.occurred_at, ev.id ] }
      else
        record.events.where.not(evidence_document_id: nil).includes(:evidence_document).order(:occurred_at, :id).to_a
      end
      doc = events.last&.evidence_document
      doc if doc && doc.company_id == record.company_id
    end

    def paired_sibling_record(correction)
      return nil if correction.paired_941x_correction_id.blank?

      Form941xCorrection.find_by(id: correction.paired_941x_correction_id, company_id: correction.company_id)
    end

    def paired_sibling_payload(partner)
      {
        id: partner.id,
        label: partner.label,
        sequence_number: partner.sequence_number,
        process_type: partner.process_type,
        amendment_track: partner.amendment_track,
        status: partner.status,
        irs_disposition: partner.irs_disposition,
        holds_quarter: partner.pending_irs_disposition?,
        total_tax_correction: Calculator.format_money(partner.total_tax_correction),
        amendment_filing_record_id: partner.amendment_filing_record_id
      }
    end

    def quarter_hold_status_payload(correction)
      pending = Form941xCorrection.where(
        company_id: correction.company_id,
        tax_year: correction.tax_year,
        quarter: correction.quarter,
        irs_disposition: "pending"
      ).order(:sequence_number, :id).to_a

      {
        held: pending.any?,
        pending_correction_ids: pending.map(&:id),
        pending_count: pending.size,
        paired_group_active: correction.paired_941x_correction_id.present?
      }
    end

    def redact_hash_strings(value)
      case value
      when Hash then value.transform_values { |entry| redact_hash_strings(entry) }
      when Array then value.map { |entry| redact_hash_strings(entry) }
      when String then W2c::Fields.redact_ssn_text(value)
      else value
      end
    end

    def money_or_nil(value)
      value.nil? ? nil : Calculator.format_money(value)
    end

    def document_payload(document)
      return nil unless document

      {
        id: document.id,
        title: document.title,
        file_name: document.file_name,
        archived: document.archived?,
        created_at: document.created_at&.iso8601
      }
    end

    def linked_agency_notices(correction)
      notices = if correction.association(:agency_notices).loaded?
        correction.agency_notices.select { |notice| notice.company_id == correction.company_id }
      else
        correction.agency_notices.where(company_id: correction.company_id).to_a
      end
      notices.sort_by { |notice| [ notice.response_due_on || Date.new(9999, 12, 31), -notice.id ] }.map do |notice|
        {
          id: notice.id,
          agency: notice.agency,
          agency_label: notice.agency_label,
          notice_code: W2c::Fields.redact_ssn_text(notice.notice_code),
          title: W2c::Fields.redact_ssn_text(notice.title),
          status: notice.status,
          response_due_on: notice.response_due_on&.iso8601
        }
      end
    end
  end
end
