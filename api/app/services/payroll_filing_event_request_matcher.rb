# frozen_string_literal: true

require "digest"
require "json"

# Shared full-target request normalizer and idempotency comparator used by both
# PayrollFilingRecordsController (fast-path & duplicate-key rescue) and
# PayrollFilingEvidenceRecorder (in-lock replay detection).
class PayrollFilingEventRequestMatcher
  class << self
    def normalize_external_original_reference(raw, strict: true)
      return nil if raw.blank?

      hash = parse_external_original_hash(raw, strict: strict)
      return :invalid if hash == :invalid

      stringified = hash.each_with_object({}) { |(k, v), acc| acc[k.to_s] = v }

      if stringified.keys.any? { |key| forbidden_document_id_key?(key) }
        return invalid_or_raise!(
          "External original document IDs cannot be stored inside external_original_reference; use external_original_document_id instead",
          strict: strict
        )
      end

      unknown_keys = stringified.keys - PayrollFilingRecord::EXTERNAL_ORIGINAL_REFERENCE_KEYS
      if unknown_keys.any?
        return invalid_or_raise!(
          "External original reference contains unsupported fields: #{unknown_keys.sort.join(', ')}",
          strict: strict
        )
      end

      raw_provider_label = stringified["provider_label"]
      raw_confirmation_number = stringified["confirmation_number"]
      raw_original_filed_on = stringified["original_filed_on"]

      unless raw_provider_label.is_a?(String)
        return invalid_or_raise!("External original provider label must be a string", strict: strict)
      end
      unless raw_confirmation_number.is_a?(String)
        return invalid_or_raise!("External original confirmation number must be a string", strict: strict)
      end
      unless raw_original_filed_on.is_a?(String)
        return invalid_or_raise!("External original filed date must be a YYYY-MM-DD string", strict: strict)
      end

      provider_label = raw_provider_label.strip
      confirmation_number = raw_confirmation_number.strip
      original_filed_on_raw = raw_original_filed_on.strip

      return invalid_or_raise!("External original provider label is required", strict: strict) if provider_label.blank?
      return invalid_or_raise!("External original confirmation number is required", strict: strict) if confirmation_number.blank?
      return invalid_or_raise!("External original filed date is required", strict: strict) if original_filed_on_raw.blank?

      original_filed_on = parse_iso_date(original_filed_on_raw)
      unless original_filed_on
        return invalid_or_raise!("External original filed date must be a valid YYYY-MM-DD date", strict: strict)
      end
      if original_filed_on > Time.current.in_time_zone("Pacific/Guam").to_date
        return invalid_or_raise!("External original filed date cannot be in the future", strict: strict)
      end

      normalized = {
        "confirmation_number" => confirmation_number,
        "original_filed_on" => original_filed_on.iso8601,
        "provider_label" => provider_label
      }

      if stringified.key?("original_medium") && !stringified["original_medium"].nil?
        raw_medium = stringified["original_medium"]
        unless raw_medium.is_a?(String)
          return invalid_or_raise!("External original medium must be electronic or paper", strict: strict)
        end
        medium = raw_medium.strip
        unless medium.in?(PayrollFilingRecord::EXTERNAL_ORIGINAL_MEDIUMS)
          return invalid_or_raise!("External original medium must be electronic or paper", strict: strict)
        end
        normalized["original_medium"] = medium
      end

      if stringified.key?("efile_required_for_original") && !stringified["efile_required_for_original"].nil?
        raw_bool = stringified["efile_required_for_original"]
        unless raw_bool == true || raw_bool == false
          return invalid_or_raise!("efile_required_for_original must be true or false", strict: strict)
        end
        normalized["efile_required_for_original"] = raw_bool
      end

      if stringified.key?("notes") && !stringified["notes"].nil?
        raw_notes = stringified["notes"]
        unless raw_notes.is_a?(String)
          return invalid_or_raise!("External original notes must be a string", strict: strict)
        end
        notes = raw_notes.strip
        normalized["notes"] = notes if notes.present?
      end

      normalized.sort.to_h
    end

    def same_request?(event:, identity:, attributes:, uploaded_file_digest: nil)
      attrs = attributes.to_h.with_indifferent_access
      record = event.payroll_filing_record

      return false unless record.attributes.slice("company_id", "filing_type", "tax_year", "quarter", "agency") == identity.stringify_keys
      return false unless event.event_type == attrs[:event_type].to_s
      return false unless event.reference_number == attrs[:reference_number].to_s.strip
      return false unless event.preparer_name == attrs[:preparer_name].to_s.strip
      return false unless event.signer_name.to_s == attrs[:signer_name].to_s.strip
      return false unless event.signer_title.to_s == attrs[:signer_title].to_s.strip
      return false unless event.download_audit_id.to_s == attrs[:download_audit_id].to_s
      return false unless event.notes.to_s.presence == attrs[:notes].to_s.presence
      return false unless same_occurred_at?(event, attrs[:occurred_at])
      return false unless same_target_record?(event, attrs[:filing_record_id])
      stored_filing_kind = event.request_filing_kind.presence || record.filing_kind
      return false unless stored_filing_kind == (attrs[:filing_kind].presence || "original").to_s
      return false unless event.request_amendment_track == attrs[:amendment_track].to_s
      return false unless same_optional_integer?(event.request_expected_head_id, attrs[:expected_head_id])
      return false unless same_optional_integer?(event.request_expected_effective_baseline_id, attrs[:expected_effective_baseline_id])
      return false unless same_requested_sequence_number?(event.request_sequence_number, attrs)
      return false unless event.correction_record_type.to_s == attrs[:correction_record_type].to_s.strip
      return false unless same_optional_integer?(event.correction_record_id, attrs[:correction_record_id])
      return false unless same_external_original_reference?(event.request_external_original_reference, attrs[:external_original_reference])
      return false unless same_optional_integer?(event.request_external_original_document_id, attrs[:external_original_document_id])
      return false unless same_correction_group_id?(event, attrs[:correction_group_id])

      same_evidence_digest?(event, uploaded_file_digest)
    end

    def parse_optional_positive_integer(raw)
      return nil if raw.nil? || raw == ""

      parsed = Integer(raw.to_s, 10, exception: false)
      return :invalid unless parsed && parsed >= 1

      parsed
    end

    # Requires an explicit calendar date: a time-only value such as "09:00"
    # would resolve against the current day and stop matching on replay.
    def parse_occurred_at(raw)
      value = raw.to_s
      parts = Date._parse(value)
      return nil unless parts.key?(:year) && parts.key?(:mon) && parts.key?(:mday)

      Time.zone.parse(value)
    rescue ArgumentError
      nil
    end

    def parse_requested_sequence_number(attrs)
      exp = parse_optional_positive_integer(attrs[:expected_sequence_number])
      seq = parse_optional_positive_integer(attrs[:sequence_number])
      return :invalid if exp == :invalid || seq == :invalid
      return :invalid if exp.present? && seq.present? && exp != seq

      exp || seq
    end

    private

    def forbidden_document_id_key?(key)
      key.in?(PayrollFilingRecord::FORBIDDEN_EXTERNAL_ORIGINAL_REFERENCE_KEYS) ||
        key.downcase.end_with?("document_id")
    end

    def parse_external_original_hash(raw, strict:)
      if raw.is_a?(String)
        parsed = JSON.parse(raw)
        return parsed if parsed.is_a?(Hash)

        return invalid_or_raise!("External original reference must be a JSON object", strict: strict)
      end

      return raw.to_unsafe_h if defined?(ActionController::Parameters) && raw.is_a?(ActionController::Parameters)
      return raw if raw.is_a?(Hash)

      invalid_or_raise!("External original reference must be a JSON object", strict: strict)
    rescue JSON::ParserError
      invalid_or_raise!("External original reference must be a valid JSON object", strict: strict)
    end

    def parse_iso_date(value)
      return nil unless value.match?(/\A\d{4}-\d{2}-\d{2}\z/)

      Date.iso8601(value)
    rescue Date::Error, ArgumentError
      nil
    end

    def invalid_or_raise!(message, strict:)
      raise PayrollFilingEvidenceRecorder::Error, message if strict

      :invalid
    end

    def same_target_record?(event, raw_id)
      requested_id = parse_optional_positive_integer(raw_id.presence)
      return false if requested_id == :invalid

      if event.request_target_omitted?
        requested_id.nil?
      elsif event.request_target_record_id.present?
        requested_id == event.request_target_record_id
      else
        requested_id.nil? || requested_id == event.payroll_filing_record_id
      end
    end

    def same_optional_integer?(stored, raw)
      parsed = parse_optional_positive_integer(raw)
      return false if parsed == :invalid

      stored == parsed
    end

    def same_requested_sequence_number?(stored, attrs)
      parsed = parse_requested_sequence_number(attrs)
      return false if parsed == :invalid

      stored == parsed
    end

    def same_external_original_reference?(stored, raw)
      return stored.nil? if raw.blank?

      normalized = normalize_external_original_reference(raw, strict: false)
      return false if normalized == :invalid

      stored == normalized
    end

    def same_correction_group_id?(event, raw_group_id)
      requested = raw_group_id.to_s.strip.presence
      event.request_correction_group_id == requested
    end

    def same_occurred_at?(event, raw_occurred_at)
      if event.request_occurred_at_omitted.nil?
        return true if raw_occurred_at.blank?

        parsed = parse_occurred_at(raw_occurred_at)
        parsed.present? && microsecond_epoch(event.occurred_at) == microsecond_epoch(parsed)
      elsif event.request_occurred_at_omitted
        raw_occurred_at.blank?
      else
        return false if raw_occurred_at.blank?

        parsed = parse_occurred_at(raw_occurred_at)
        parsed.present? && microsecond_epoch(event.occurred_at) == microsecond_epoch(parsed)
      end
    end

    def microsecond_epoch(time)
      (time.to_i * 1_000_000) + (time.nsec / 1_000)
    end

    def same_evidence_digest?(event, uploaded_file_digest)
      if event.request_filing_kind.present?
        return uploaded_file_digest.presence == event.request_evidence_digest.presence
      end

      return uploaded_file_digest.blank? if event.evidence_document_id.nil?
      return false if uploaded_file_digest.blank?

      legacy_digest = legacy_evidence_document_digest(event)
      legacy_digest.present? && legacy_digest == uploaded_file_digest
    end

    # A storage outage raises (R2StorageService::DownloadError) so the caller
    # can retry; only a missing object reads as a different request.
    def legacy_evidence_document_digest(event)
      doc = event.evidence_document
      return nil unless doc&.file_key.present?

      bytes = R2StorageService.new.download(doc.file_key)
      return nil if bytes.nil?

      Digest::SHA256.hexdigest(bytes)
    end
  end
end
