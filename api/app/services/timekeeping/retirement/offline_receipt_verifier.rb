# frozen_string_literal: true

module Timekeeping
  module Retirement
    # Verifies a corrected-hours link's accepted receipt with the prior
    # timekeeping service detached (p5.04, #901), from local rows only. It
    # never builds a TimeTracking::Client: the client refuses an inactive
    # source even for historical checks, and a detached service must not be
    # reached.
    #
    # Two receipts are accepted:
    # - a retained remote receipt, accepted from live AIRE before detachment:
    #   checked field by field against the link's own payload exactly as the
    #   client's historical check does (installation identity, the exact
    #   entry, the binding's request digest and command), never overwritten;
    # - a detached local receipt, written with the link when the correction
    #   was committed while detached (DetachedFinancialCorrectionService): its
    #   contract, the link's request digest, the verified snapshot it names
    #   and the predecessor's local void evidence.
    module OfflineReceiptVerifier
      class Error < StandardError; end

      LOCAL_MODE = "detached_local_retirement"
      LOCAL_CONTRACT = "payroll_obligation_correction_detached_v1"
      CAPABILITY = "payroll_obligation_correction_v1"
      SCALAR_FIELDS = %w[
        event_id status external_system external_pay_period_id external_payroll_item_id contract_version
        source_time_entry_id source_user_uuid source_line_key source_kind
      ].freeze
      HOUR_FIELDS = %w[total_hours regular_hours overtime_hours].freeze
      PAYMENT_FIELDS = %w[payment_method payment_reference payment_effective_on].freeze

      module_function

      def local?(receipt)
        receipt.is_a?(Hash) && receipt["mode"] == LOCAL_MODE
      end

      def verify!(link)
        raise Error, "The corrected-hours receipt was never accepted" unless link.accepted?
        raise Error, "The corrected-hours link changed after it was recorded" unless link.valid?

        local?(link.accepted_receipt) ? verify_local!(link) : verify_retained_remote!(link)
      end

      def verify_local!(link)
        receipt = link.accepted_receipt
        evidence = receipt["predecessor_void_evidence"]
        snapshot = ExternalWorkforceSnapshot.find_by(id: receipt["snapshot_id"], company_id: link.company_id)
        accepted_by = User.find_by(id: receipt["accepted_by_user_id"])
        company = link.payroll_item.company
        valid = receipt["contract"] == LOCAL_CONTRACT &&
          receipt["request_digest"] == link.request_digest && link.request_digest == TimeTracking::CanonicalPayload.checksum(link.payload) &&
          snapshot&.status == "verified" && snapshot.source_system == CheckNonClearingProof::SOURCE_SYSTEM &&
          receipt["snapshot_bundle_sha256"] == snapshot.bundle_sha256 &&
          evidence.is_a?(Hash) && evidence["evidence_id"].present? &&
          evidence["evidence_id"] == link.payload.dig("obligation_correction", "predecessor", "payment_voided_event_id") &&
          evidence["predecessor_payroll_item_id"].to_s == link.predecessor_payroll_item_id.to_s &&
          accepted_by.present? && accepted_by.organization_id == company.organization_id
        raise Error, "The detached corrected-hours receipt does not match its link" unless valid

        true
      end

      # The client's historical receipt check, run locally.
      def verify_retained_remote!(link)
        response = link.accepted_receipt
        expected = link.payload
        source = link.original_allocation.time_tracking_source
        raise Error, "Verify the source installation identity before using its receipt" unless source.remote_identity_pinned?

        identity = TimeTracking::ConnectionIdentity.validate!(source: source, payload: response)
        raise Error, "The retained receipt omitted its verified correction descriptor" if identity.legacy || !identity.capabilities.include?(CAPABILITY)

        event = response["entry_processing"]
        valid = event.is_a?(Hash) && SCALAR_FIELDS.all? { |key| event[key] == expected[key] } &&
          HOUR_FIELDS.all? { |key| exact_decimal?(event[key], expected[key]) } &&
          Time.iso8601(event["occurred_at"].to_s) == Time.iso8601(expected.fetch("occurred_at"))
        metadata = expected.fetch("metadata", {})
        raise Error, "The retained receipt's metadata must be an object" unless metadata.is_a?(Hash)

        metadata = metadata.deep_dup
        metadata["payment_effective_on"] = expected["payment_effective_on"] if expected.key?("payment_effective_on")
        if expected["status"] == "payment_cancelled"
          metadata["original_payment_effective_on_known"] = expected["payment_effective_on"].present?
          metadata["original_payment_effective_on"] = expected["payment_effective_on"].presence
        end
        valid &&= event["metadata"].is_a?(Hash) && event["metadata"] == metadata
        valid &&= PAYMENT_FIELDS.all? { |key| event[key].presence == expected[key].presence }
        binding = response["obligation_correction"]
        valid &&= binding.is_a?(Hash) && binding["binding_id"].to_s.match?(/\A[1-9]\d*\z/) &&
          binding["request_digest"] == TimeTracking::CanonicalPayload.checksum(expected) &&
          binding["command"] == expected.fetch("obligation_correction")
        raise Error, "The retained receipt does not acknowledge the exact corrected payroll ownership" unless valid

        true
      rescue TimeTracking::ConnectionIdentity::Error, ArgumentError, TypeError, KeyError => e
        raise Error, "The retained receipt needs review: #{e.message}"
      end

      def exact_decimal?(actual, expected)
        return false unless actual.is_a?(String) || actual.is_a?(Numeric)

        amount = BigDecimal(actual.to_s)
        wanted = BigDecimal(expected.to_s)
        amount.finite? && wanted.finite? && amount == wanted
      rescue ArgumentError, TypeError
        false
      end
    end
  end
end
