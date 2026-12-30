# frozen_string_literal: true

module W2c
  # JSON shapes for the staff W-2c workspace. SSNs are always masked, and
  # text this workspace did not validate (filing confirmation numbers, proof
  # file names and titles) has SSN-shaped digits redacted.
  module Serializer
    module_function

    def summary(batch)
      items = batch.items.to_a
      {
        id: batch.id,
        tax_year: batch.tax_year,
        sequence_number: batch.sequence_number,
        display_name: batch.display_name,
        status: batch.status,
        target_agencies: batch.target_agencies,
        reason_summary: batch.reason_summary,
        item_count: items.size,
        furnished_count: items.count(&:furnished?),
        ssa_original_complete_verified: batch.ssa_original_complete_verified,
        ssa_submission_channel: batch.ssa_submission_channel,
        manual_ssa_review_required: batch.manual_ssa_review_required,
        ssa_original_filing_record_id: batch.ssa_original_filing_record_id,
        drt_original_filing_record_id: batch.drt_original_filing_record_id,
        ssa_filing_record_id: batch.ssa_filing_record_id,
        drt_filing_record_id: batch.drt_filing_record_id,
        baseline_verified: batch.baseline_verified_at.present?,
        prepared_by_name: batch.prepared_by&.name,
        linked_agency_notices: linked_agency_notices(batch),
        lock_version: batch.lock_version,
        created_at: batch.created_at.iso8601,
        updated_at: batch.updated_at.iso8601
      }
    end

    def detail(batch, writable:, switch_on:, can_mark_ready: false)
      items = batch.items.includes(:employee, :furnished_by).to_a
      resolver = W2c::CumulativeBaselineResolver.new(company_id: batch.company_id, tax_year: batch.tax_year, excluding_batch_id: batch.id)
      eligibility = W2c::ChannelEligibility.evaluate(batch)
      users = users_by_id(batch)
      evidence = evidence_history(batch, users)
      # Keep EFW2C preflight alerts visible while an export is still actionable
      # (pre-filing statuses, or filed with no SSA record / a rejected SSA record);
      # hide stale profile alerts once SSA submission is recorded or accepted.
      efw2c_actionable = batch.status.in?(%w[draft reviewed ready_to_file]) ||
        (batch.status == "filed" && (batch.ssa_filing_record.nil? || batch.ssa_filing_record.status == "rejected"))
      efw2c_problems = efw2c_actionable ? W2c::Readiness.efw2c_problems(batch, eligibility: eligibility) : []
      latest_download = batch.latest_efw2c_download_audit

      summary(batch).merge(
        company_id: batch.company_id,
        company_name: batch.company.name,
        demo: batch.company.demo?,
        originals: batch.target_agencies.index_with { |agency| original(batch, agency, evidence) },
        ssa_complete: {
          verified: batch.ssa_original_complete_verified,
          verified_on: batch.ssa_original_complete_metadata["verified_on"],
          reference_or_note: batch.ssa_original_complete_metadata["reference_or_note"],
          verified_by_name: users[batch.ssa_original_complete_metadata["verified_by_id"].to_i]&.name,
          original_source: batch.ssa_original_complete_metadata["original_source"]
        },
        ssa_submission_channel: batch.ssa_submission_channel,
        manual_ssa_review_required: batch.manual_ssa_review_required || eligibility.manual_ssa_review_required,
        channel_eligibility: channel_eligibility_payload(eligibility, users),
        ssa_channel_payload: batch.targets?("ssa") ? W2c::ChannelEligibility.ssa_channel_payload(batch) : [],
        efw2c_download: {
          recorded: latest_download.present?,
          latest_digest: latest_download&.metadata&.dig("file_digest"),
          downloaded_at: latest_download&.created_at&.iso8601,
          downloaded_by_name: latest_download&.actor_name || users[latest_download&.user_id.to_i]&.name,
          rcw_count: latest_download&.metadata&.dig("rcw_count"),
          rco_count: latest_download&.metadata&.dig("rco_count")
        },
        filing_records: {
          ssa: batch.ssa_filing_record && filing_record(batch.ssa_filing_record),
          drt: batch.drt_filing_record && filing_record(batch.drt_filing_record)
        },
        amendment_chains: amendment_chains(batch),
        drt_sibling_tracking: drt_sibling(batch, users),
        baseline: {
          verified_at: batch.baseline_verified_at&.iso8601,
          verified_by_name: batch.baseline_verified_by&.name,
          adjustments: Array(batch.baseline_adjustments).map do |entry|
            entry.slice("agency", "employee_id", "values", "source", "reason", "proof_reference", "verified_on", "effective_on", "recorded_at")
              .merge("verified_by_name" => users[entry["verified_by_id"].to_i]&.name)
          end
        },
        shared_baseline: {
          required: batch.combined? && items.any? { |item| resolver.shared_baseline_unverified?(item: item) },
          attested: batch.shared_baseline_attested?,
          verified_on: batch.shared_baseline_attestation["verified_on"],
          reference_or_note: batch.shared_baseline_attestation["reference_or_note"],
          verified_by_name: users[batch.shared_baseline_attestation["verified_by_id"].to_i]&.name
        },
        reviewed_at: batch.reviewed_at&.iso8601,
        reviewed_by_name: batch.reviewed_by&.name,
        inputs_fingerprint: batch.inputs_fingerprint,
        evidence_history: evidence,
        items: items.map { |item| item(item, batch: batch, resolver: resolver) },
        w3c_totals: W2c::W3cTotals.call(items),
        readiness: {
          review_blockers: batch.status == "draft" ? W2c::Readiness.review_blockers(batch, eligibility: eligibility) : [],
          ready_blockers: batch.status == "reviewed" ? W2c::Readiness.ready_blockers(batch, eligibility: eligibility, efw2c_all: efw2c_problems) : [],
          efw2c_problems: efw2c_problems
        },
        permissions: {
          writable: writable,
          switch_on: switch_on,
          editable: writable && batch.editable?,
          can_mark_ready: writable && can_mark_ready,
          can_download_efw2c: can_mark_ready && !batch.company.practice_copy? && (!batch.company.demo? || LocalDeployment.local?),
          demo_efw2c_blocked: batch.company.demo? && !LocalDeployment.local?,
          can_attest_manual_ssa_review: writable && can_mark_ready
        }
      )
    end

    def item(item, batch:, resolver:)
      {
        id: item.id,
        employee_id: item.employee_id,
        employee_name: item.employee&.full_name,
        before_ssn_masked: item.before_ssn_masked,
        after_ssn_masked: item.after_ssn_masked,
        ssn_changed: item.ssn_changed?,
        before_values: item.canonical_before,
        after_values: item.canonical_after,
        delta_values: item.delta_values,
        changed_fields: item.changed_fields,
        correction_reason: item.correction_reason,
        touches_federal_fica: item.touches_federal_fica,
        touches_guam_withholding: item.touches_guam_withholding,
        furnishing_method: item.furnishing_method,
        furnished_at: item.furnished_at&.iso8601,
        furnished_by_name: item.furnished_by&.name,
        cumulative_baselines: batch.target_agencies.index_with do |agency|
          result = resolver.effective_for(item: item, agency: agency)
          next nil unless result

          baseline(result).merge(mismatched_fields: resolver.mismatches(item: item, agency: agency))
        end,
        divergent_shared_fields: batch.combined? ? resolver.divergent_shared_fields(item: item) : []
      }
    end

    def baseline(result)
      {
        ssn_masked: result.ssn_masked,
        baseline_fingerprint: result.fingerprint,
        values: result.values,
        source_batch_ids: result.source_batch_ids,
        adjustment_count: result.adjustment_count
      }
    end

    # Masked accepted-history baseline per target agency for the item editor.
    # An agency without accepted W-2c history returns nil.
    def employee_baseline(batch, employee)
      resolver = W2c::CumulativeBaselineResolver.new(company_id: batch.company_id, tax_year: batch.tax_year, excluding_batch_id: batch.id)
      {
        employee_id: employee.id,
        baselines: batch.target_agencies.index_with do |agency|
          result = resolver.resolve(agency: agency, employee_id: employee.id)
          result && baseline(result)
        end
      }
    end

    def original(batch, agency, evidence)
      record = batch.original_filing_record_for(agency)
      document = batch.external_document_for(agency)
      {
        source: record ? "in_app" : (batch.external_reference_for(agency).present? || document ? "external" : nil),
        filing_record: record && filing_record(record, include_proof: false),
        external_reference: batch.external_reference_for(agency),
        external_document: document && {
          id: document.id,
          title: W2c::Fields.redact_ssn_text(document.title),
          file_name: W2c::Fields.redact_ssn_text(document.file_name),
          archived: document.archived?
        },
        evidence_history: evidence.select { |entry| entry[:agency] == agency }
      }
    end

    def filing_record(record, include_proof: true)
      proof_doc = include_proof ? latest_proof_document(record) : nil
      {
        id: record.id,
        filing_type: record.filing_type,
        tax_year: record.tax_year,
        agency: record.agency,
        status: record.status,
        confirmation_number: W2c::Fields.redact_ssn_text(record.confirmation_number),
        submitted_at: record.submitted_at&.iso8601,
        sequence_number: record.sequence_number,
        proof_document_id: proof_doc&.id,
        proof_filename: proof_doc && W2c::Fields.redact_ssn_text(proof_doc.file_name)
      }
    end

    def latest_proof_document(record)
      events = if record.association(:events).loaded?
        record.events.select { |ev| ev.evidence_document_id.present? }.sort_by { |ev| [ ev.occurred_at, ev.id ] }
      else
        record.events.where.not(evidence_document_id: nil).includes(:evidence_document).order(:occurred_at, :id).to_a
      end
      doc = events.last&.evidence_document
      doc if doc && doc.company_id == record.company_id
    end

    def drt_sibling(batch, users)
      tracking = batch.drt_sibling_tracking || {}
      return nil unless batch.targets?("drt")

      {
        channel: tracking["channel"],
        status: tracking["status"] || "not_started",
        reference: tracking["reference"],
        submitted_on: tracking["submitted_on"],
        notes: tracking["notes"],
        updated_at: tracking["updated_at"],
        updated_by_name: users[tracking["updated_by_id"].to_i]&.name
      }
    end

    # Active and replaced proof documents from the immutable AuditLog trail.
    def evidence_history(batch, users)
      logs = AuditLog.where(company_id: batch.company_id, record_type: "w2c_correction_batches", record_id: batch.id,
        action: W2cCorrectionBatch::EVIDENCE_AUDIT_ACTION).order(:created_at, :id).to_a
      documents = ClientDocument.where(company_id: batch.company_id, id: logs.map { |log| log.metadata["new_document_id"] }.compact)
        .index_by(&:id)
      active_ids = [ batch.ssa_external_original_document_id, batch.drt_external_original_document_id ].compact
      logs.filter_map do |log|
        document = documents[log.metadata["new_document_id"].to_i]
        next unless document

        {
          agency: log.metadata["agency"],
          document_id: document.id,
          title: W2c::Fields.redact_ssn_text(document.title),
          file_name: W2c::Fields.redact_ssn_text(document.file_name),
          previous_document_id: log.metadata["previous_document_id"],
          linked_at: log.created_at.iso8601,
          linked_by_name: users[log.user_id.to_i]&.name || log.actor_name,
          source: log.metadata["source"],
          active: active_ids.include?(document.id)
        }
      end
    end

    def channel_eligibility_payload(eligibility, users)
      payload = eligibility.to_h
      if payload[:form_8508_waiver].is_a?(Hash)
        payload[:form_8508_waiver] = payload[:form_8508_waiver].merge(
          "recorded_by_name" => users[payload[:form_8508_waiver]["recorded_by_id"].to_i]&.name
        )
      end
      if payload[:manual_ssa_review].is_a?(Hash)
        payload[:manual_ssa_review] = payload[:manual_ssa_review].merge(
          "reviewed_by_name" => users[payload[:manual_ssa_review]["reviewed_by_id"].to_i]&.name
        )
      end
      payload
    end

    def amendment_chains(batch)
      pre_2026 = batch.tax_year.to_i < YearEnd::Checklist::FIRST_TAX_YEAR
      agencies = pre_2026 ? (batch.target_agencies + %w[legacy]).uniq : batch.target_agencies
      records = PayrollFilingRecord.where(
        company_id: batch.company_id,
        filing_type: "w2_gu_w3_ss",
        tax_year: batch.tax_year,
        quarter: nil,
        agency: agencies
      ).order(:sequence_number, :id).to_a
      legacy_originals = pre_2026 ? records.select { |row| row.agency == "legacy" && row.original? } : []

      batch.target_agencies.index_with do |agency|
        agency_records = records.select { |row| row.agency == agency }
        state = PayrollFilingRecord.amendment_chain_state(
          records: agency_records,
          amendment_track: "",
          legacy_originals: legacy_originals
        )
        linked = batch.agency_filing_record_for(agency)
        {
          chain_head_id: state[:chain_head]&.id,
          effective_baseline_id: state[:effective_baseline]&.id,
          in_flight_amendment_id: state[:in_flight_amendment]&.id,
          linked_filing_record_id: linked&.id,
          linked_status: linked&.status,
          can_record_submission: batch.status.in?(%w[ready_to_file filed]) && (linked.nil? || linked.status == "rejected") && state[:in_flight_amendment].nil?,
          event_type: linked&.status == "rejected" ? "resubmitted" : "submitted"
        }
      end
    end

    def users_by_id(batch)
      meta = batch.ssa_original_complete_metadata || {}
      ids = [
        meta["verified_by_id"],
        meta.dig("form_8508_waiver", "recorded_by_id"),
        meta.dig("manual_ssa_review", "reviewed_by_id"),
        (batch.drt_sibling_tracking || {})["updated_by_id"],
        batch.shared_baseline_attestation["verified_by_id"]
      ]
      ids += Array(batch.baseline_adjustments).map { |entry| entry["verified_by_id"] }
      ids += AuditLog.where(company_id: batch.company_id, record_type: "w2c_correction_batches", record_id: batch.id,
        action: [ W2cCorrectionBatch::EVIDENCE_AUDIT_ACTION, W2cCorrectionBatch::EFW2C_DOWNLOAD_AUDIT_ACTION ]).pluck(:user_id)
      User.where(id: ids.compact.map(&:to_i).uniq).index_by(&:id)
    end

    def linked_agency_notices(batch)
      notices = if batch.association(:agency_notices).loaded?
        batch.agency_notices.select { |notice| notice.company_id == batch.company_id }
      else
        batch.agency_notices.where(company_id: batch.company_id).to_a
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
