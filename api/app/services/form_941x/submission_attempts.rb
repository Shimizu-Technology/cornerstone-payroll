# frozen_string_literal: true

module Form941x
  # Resolves every PayrollFilingRecord submission attempt ever bound to a
  # Form941xCorrection and evaluates attempt-bound MeF processing rejection
  # eligibility for `abandoned_unfiled` (IRS Pub. 4163 §3.19).
  #
  # Every recorded submission attempt MUST have a confirmed unfiled MeF
  # processing rejection (status == "rejected" with a rejected event on that
  # exact filing_record_id carrying mef_processing_rejection: true,
  # mef_submission_id, rejected_at, and reject_codes). If ANY earlier attempt
  # lacks confirmed unfiled MeF rejection, `abandoned_unfiled` is refused and
  # verified IRS withdrawal/resolution proof (`withdrawn_or_resolved`) is
  # required to release the quarter hold.
  class SubmissionAttempts
    Attempt = Struct.new(
      :record,
      :rejection_event,
      :mef_processing_rejection_confirmed,
      :proof_document,
      keyword_init: true
    ) do
      def id
        record.id
      end

      def sequence_number
        record.sequence_number
      end

      def status
        record.status
      end

      def mef_rejection_metadata
        rejection_event&.mef_rejection_metadata
      end

      def redacted_mef_rejection_metadata
        raw = mef_rejection_metadata
        return nil unless raw.is_a?(Hash)

        redacted = raw.deep_dup
        if redacted["mef_submission_id"].is_a?(String)
          redacted["mef_submission_id"] = W2c::Fields.redact_ssn_text(redacted["mef_submission_id"])
        end
        if redacted["reject_codes"].is_a?(Array)
          redacted["reject_codes"] = redacted["reject_codes"].map do |code|
            code.is_a?(String) ? W2c::Fields.redact_ssn_text(code) : code
          end
        end
        redacted
      end

      def payload
        {
          id: record.id,
          attempt_id: record.id,
          sequence_number: record.sequence_number,
          amendment_track: record.amendment_track,
          correction_group_id: record.correction_group_id,
          status: record.status,
          confirmation_number: W2c::Fields.redact_ssn_text(record.confirmation_number),
          submitted_at: record.submitted_at&.iso8601,
          resolved_at: record.resolved_at&.iso8601,
          supersedes_filing_record_id: record.supersedes_filing_record_id,
          mef_processing_rejection_confirmed: mef_processing_rejection_confirmed,
          mef_rejection: redacted_mef_rejection_metadata,
          proof_document_id: proof_document&.id,
          proof_filename: proof_document && W2c::Fields.redact_ssn_text(proof_document.file_name)
        }
      end
    end

    def self.for(correction)
      new(correction).call
    end

    def self.abandoned_unfiled_eligibility(correction, attempts: nil)
      resolved = attempts || self.for(correction)
      return not_eligible_payload("No recorded submission attempts exist with confirmed unfiled MeF processing rejection proof. Record the rejected submission attempt with MeF rejection proof, or release the hold using withdrawn_or_resolved with verified IRS withdrawal/resolution proof.", []) if resolved.empty?

      unconfirmed = resolved.reject(&:mef_processing_rejection_confirmed)
      if unconfirmed.empty?
        {
          eligible: true,
          attempt_count: resolved.size,
          unconfirmed_attempt_ids: [],
          reason: nil
        }
      else
        labels = unconfirmed.map { |attempt| "##{attempt.sequence_number} (#{attempt.status.tr('_', ' ')})" }.join(", ")
        reason = "Cannot record abandoned_unfiled: submission attempt(s) #{labels} lack a confirmed unfiled MeF " \
          "processing rejection (IRS Pub. 4163 §3.19), so an earlier transmission may have been filed with the IRS. " \
          "Release the quarter hold using withdrawn_or_resolved with verified IRS withdrawal or resolution proof instead."
        not_eligible_payload(reason, unconfirmed.map(&:id), attempt_count: resolved.size)
      end
    end

    def self.not_eligible_payload(reason, unconfirmed_ids, attempt_count: 0)
      {
        eligible: false,
        attempt_count: attempt_count,
        unconfirmed_attempt_ids: unconfirmed_ids,
        reason: reason
      }
    end
    private_class_method :not_eligible_payload

    def initialize(correction)
      @correction = correction
    end

    def call
      return [] unless @correction.persisted?

      direct_ids = PayrollFilingEvent.where(
        company_id: @correction.company_id,
        correction_record_type: "Form941xCorrection",
        correction_record_id: @correction.id
      ).pluck(:payroll_filing_record_id)
      direct_ids << @correction.amendment_filing_record_id if @correction.amendment_filing_record_id.present?
      direct_ids.uniq!
      return [] if direct_ids.empty?

      track_records = PayrollFilingRecord.amendments
        .where(
          company_id: @correction.company_id,
          filing_type: "federal_941",
          tax_year: @correction.tax_year,
          quarter: @correction.quarter,
          agency: "",
          amendment_track: @correction.amendment_track
        )
        .includes(events: :evidence_document)
        .order(:sequence_number, :id)
        .to_a
      records_by_id = track_records.index_by(&:id)

      # Ensure any directly linked filing record is included even if its track
      # metadata differed in a synthetic fixture.
      missing_ids = direct_ids - records_by_id.keys
      if missing_ids.any?
        PayrollFilingRecord.where(company_id: @correction.company_id, id: missing_ids)
          .includes(events: :evidence_document)
          .each { |rec| records_by_id[rec.id] = rec }
      end

      other_owner_ids = other_correction_record_ids
      collected_ids = direct_ids.to_set

      queue = direct_ids.dup
      while (current_id = queue.shift)
        record = records_by_id[current_id]
        next unless record&.supersedes_filing_record_id.present?

        parent = records_by_id[record.supersedes_filing_record_id]
        next unless parent&.amendment?
        next if collected_ids.include?(parent.id)
        next if other_owner_ids.include?(parent.id)
        next unless parent_belongs_to_correction?(parent)

        collected_ids.add(parent.id)
        queue << parent.id
      end

      collected_ids
        .filter_map { |id| records_by_id[id] }
        .sort_by { |rec| [ rec.sequence_number.to_i, rec.id.to_i ] }
        .map { |rec| build_attempt(rec) }
    end

    private

    def other_correction_record_ids
      (
        Form941xCorrection.where(
          company_id: @correction.company_id,
          tax_year: @correction.tax_year,
          quarter: @correction.quarter
        ).where.not(id: @correction.id)
          .where.not(amendment_filing_record_id: nil)
          .pluck(:amendment_filing_record_id) +
        PayrollFilingEvent.where(
          company_id: @correction.company_id,
          correction_record_type: "Form941xCorrection"
        ).where.not(correction_record_id: @correction.id)
          .pluck(:payroll_filing_record_id)
      ).to_set
    end

    def parent_belongs_to_correction?(parent)
      return true if parent.events.any? { |ev| ev.correction_record_type == "Form941xCorrection" && ev.correction_record_id == @correction.id }
      return true if @correction.correction_group_id.present? && parent.correction_group_id == @correction.correction_group_id

      parent.status == "rejected"
    end

    def build_attempt(record)
      ordered_events = record.events.sort_by { |ev| [ ev.occurred_at, ev.id ] }
      rejection_event = ordered_events.reverse.find { |ev| ev.event_type == "rejected" }
      confirmed = record.status == "rejected" && rejection_event&.confirmed_mef_processing_rejection? == true
      proof_event = ordered_events.reverse.find { |ev| ev.evidence_document_id.present? }
      proof_doc = proof_event&.evidence_document
      proof_doc = nil unless proof_doc && proof_doc.company_id == record.company_id
      Attempt.new(
        record: record,
        rejection_event: rejection_event,
        mef_processing_rejection_confirmed: confirmed,
        proof_document: proof_doc
      )
    end
  end
end
