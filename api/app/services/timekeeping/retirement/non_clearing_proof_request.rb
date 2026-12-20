# frozen_string_literal: true

module Timekeeping
  module Retirement
    # One operator request to record non-clearing proof for a legacy AIRE
    # check (p5.04, #901): its inputs parsed strictly (exact integer cents,
    # ISO dates, bounded references) and the canonical SHA-256 request digest
    # an idempotent retry must match. Parsing reads nothing from the
    # database; the locked services compare these values to the locked rows.
    class NonClearingProofRequest
      class Invalid < ArgumentError; end

      FIELDS = %i[
        proof_kind pending_presentment_disposition evidence_reference destruction_attestation_reference confirmed_on
        stop_payment_expires_on external_workforce_snapshot_id original_check_number original_amount_cents reason
        idempotency_key replacement_check_number prior_proof_id
      ].freeze

      attr_reader :operation_kind, :proof_kind, :pending_presentment_disposition, :evidence_reference,
        :destruction_attestation_reference, :confirmed_on, :stop_payment_expires_on, :external_workforce_snapshot_id,
        :original_check_number, :normalized_check_number, :original_amount_cents, :reason, :idempotency_key,
        :replacement_check_number, :prior_proof_id

      def initialize(operation_kind:, **params)
        unknown = params.keys - FIELDS
        raise Invalid, "Unknown proof fields: #{unknown.sort.join(', ')}" if unknown.any?
        raise Invalid, "Unknown operation" unless CheckNonClearingProof::OPERATION_KINDS.include?(operation_kind)

        @operation_kind = operation_kind
        @proof_kind = choice(params[:proof_kind], CheckNonClearingProof::PROOF_KINDS, "proof kind")
        @pending_presentment_disposition = choice(params[:pending_presentment_disposition],
          CheckNonClearingProof::PROOF_DISPOSITIONS.fetch(@proof_kind), "pending presentment disposition for this proof kind")
        @evidence_reference = reference(params[:evidence_reference], "Bank evidence reference")
        @destruction_attestation_reference = destruction(params[:destruction_attestation_reference])
        @confirmed_on = date(params[:confirmed_on], "Bank confirmation date")
        @stop_payment_expires_on = params[:stop_payment_expires_on].presence && date(params[:stop_payment_expires_on], "Stop-payment expiry")
        @external_workforce_snapshot_id = identifier(params[:external_workforce_snapshot_id], "Verified AIRE snapshot")
        @original_check_number = params[:original_check_number].to_s
        @normalized_check_number = CheckNumberIdentity.normalize(@original_check_number)
        raise Invalid, "Enter the original check number" unless @normalized_check_number
        @original_amount_cents = cents(params[:original_amount_cents])
        @reason = params[:reason].to_s.strip
        if @reason.length < CheckNonClearingProof::REASON_MINIMUM
          raise Invalid, "Enter a reason of at least #{CheckNonClearingProof::REASON_MINIMUM} characters"
        end
        @idempotency_key = params[:idempotency_key].to_s.strip
        unless @idempotency_key.present? && @idempotency_key.length <= CheckNonClearingProof::IDEMPOTENCY_KEY_LIMIT
          raise Invalid, "Send an idempotency key of 1 to #{CheckNonClearingProof::IDEMPOTENCY_KEY_LIMIT} characters"
        end
        @replacement_check_number = params[:replacement_check_number].to_s.strip.presence
        if @replacement_check_number && operation_kind != CheckNonClearingProof::REISSUE
          raise Invalid, "A replacement check number belongs only to a reissue"
        end
        @prior_proof_id = params[:prior_proof_id].presence && identifier(params[:prior_proof_id], "Prior proof")
        unless (operation_kind == CheckNonClearingProof::RENEWAL) == @prior_proof_id.present?
          raise Invalid, "A stop-payment renewal, and only a renewal, names its prior proof"
        end
        validate_dates!
      end

      # The canonical SHA-256 of everything this request asks, bound to the
      # paycheck, period and frozen allocation lines it was asked against.
      def digest(item:, allocation_ids:)
        TimeTracking::CanonicalPayload.checksum(
          "operation_kind" => operation_kind, "company_id" => item.company_id.to_s, "pay_period_id" => item.pay_period_id.to_s,
          "payroll_item_id" => item.id.to_s, "original_check_number" => original_check_number,
          "normalized_check_number" => normalized_check_number, "original_amount_cents" => original_amount_cents.to_s,
          "proof_kind" => proof_kind, "pending_presentment_disposition" => pending_presentment_disposition,
          "evidence_reference" => evidence_reference, "destruction_attestation_reference" => destruction_attestation_reference,
          "confirmed_on" => confirmed_on.iso8601, "stop_payment_expires_on" => stop_payment_expires_on&.iso8601,
          "external_workforce_snapshot_id" => external_workforce_snapshot_id.to_s,
          "allocation_ids_sorted" => allocation_ids.map(&:to_i).sort.map(&:to_s),
          "requested_replacement_check_number" => replacement_check_number, "prior_proof_id" => prior_proof_id&.to_s,
          "reason" => reason
        )
      end

      def stop_payment?
        CheckNonClearingProof::STOP_PAYMENT_KINDS.include?(proof_kind)
      end

      private

      def validate_dates!
        today = PayrollBusinessClock.today
        raise Invalid, "The bank confirmation date cannot be in the future" if confirmed_on > today
        if stop_payment_expires_on.nil?
          raise Invalid, "Enter the stop payment's expiry date" if stop_payment? || operation_kind == CheckNonClearingProof::RENEWAL
          return
        end
        raise Invalid, "The stop payment cannot expire before it was confirmed" if stop_payment_expires_on < confirmed_on
        raise Invalid, "The stop payment has already expired" if stop_payment_expires_on < today
      end

      def choice(value, allowed, label)
        text = value.to_s
        raise Invalid, "Choose a valid #{label}" unless allowed.include?(text)

        text
      end

      def reference(value, label)
        text = value.to_s.strip
        unless text.present? && text.length <= CheckNonClearingProof::REFERENCE_LIMIT
          raise Invalid, "#{label} must be 1 to #{CheckNonClearingProof::REFERENCE_LIMIT} characters"
        end

        text
      end

      # Recorded on its own, never folded into the bank reference.
      def destruction(value)
        if proof_kind == CheckNonClearingProof::DESTRUCTION
          reference(value, "Payer destruction attestation reference")
        elsif value.to_s.strip.present?
          raise Invalid, "A destruction attestation belongs only to a Positive Pay void"
        end
      end

      def date(value, label)
        return value if value.is_a?(Date) && !value.is_a?(DateTime)

        Date.iso8601(value.to_s)
      rescue Date::Error
        raise Invalid, "#{label} must be a date (YYYY-MM-DD)"
      end

      def identifier(value, label)
        text = value.to_s
        raise Invalid, "#{label} is required" unless text.match?(/\A[1-9]\d{0,18}\z/)

        Integer(text, 10)
      end

      # Whole cents only: an integer, or a string of digits. A decimal or
      # fractional value is refused before any cast, never rounded.
      def cents(value)
        amount = case value
        when Integer then value
        when String then value.match?(/\A[1-9]\d{0,17}\z/) ? Integer(value, 10) : nil
        end
        raise Invalid, "Enter the original amount in whole cents" unless amount&.positive?

        amount
      end
    end
  end
end
