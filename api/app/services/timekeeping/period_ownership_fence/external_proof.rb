# frozen_string_literal: true

require "openssl"

module Timekeeping
  module PeriodOwnershipFence
    # The external time source's proof that it fenced its writer (p3.16, #889),
    # and the signed release Payroll hands back when native timekeeping rolls
    # back. Both are small JSON objects with a SHA-256 checksum over their
    # canonical form and, when the source has a shared secret, an HMAC-SHA256
    # signature of that checksum. The exact shape is documented in
    # docs/TIMEKEEPING_PERIOD_OWNERSHIP_FENCE.md.
    module ExternalProof
      DIRECTION = "activate_native"
      RELEASE_DIRECTION = "release_external"
      # Every in-flight external write kind the source must account for. Each
      # is { "observed": n, "accounted": n }: observed items were drained,
      # cancelled or pinned (precreated drafts) so none can still land.
      IN_FLIGHT_CATEGORIES = %w[
        open_shifts pending_finalizers in_flight_batches in_flight_imports
        undelivered_calendar_publications precreated_drafts
      ].freeze
      CHECKSUM_FORMAT = /\A[0-9a-f]{64}\z/
      MAX_CLOCK_SKEW = 5.minutes

      module_function

      def checksum(payload)
        TimeTracking::CanonicalPayload.checksum(payload.except("checksum", "signature"))
      end

      def sign(source, checksum)
        return unless source&.shared_secret_configured?

        OpenSSL::HMAC.hexdigest("SHA256", source.shared_secret, checksum)
      end

      # Returns the stored proof facts or raises PeriodOwnershipFence::Error.
      def verify!(raw, fence:, source:, now: Time.current)
        proof = normalize(raw)
        validate_shape!(proof)
        validate_generation!(proof, fence)
        validate_binding!(proof, fence, source)
        fenced_at = parse_time!(proof["fenced_at"], "fenced_at", now)
        accounted_at = parse_time!(proof["accounted_at"], "accounted_at", now)
        validate_fenced!(proof, fence)
        validate_in_flight!(proof)
        verify_integrity!(proof, source)
        { proof: proof.except("signature"), checksum: proof.fetch("checksum"), fenced_at: fenced_at, accounted_at: accounted_at }
      end

      # What AIRE verifies before it reopens its writer after a rollback.
      def release_payload(fence:, source:, native_inventory:, now: Time.current)
        payload = {
          "contract_version" => CONTRACT_VERSION,
          "direction" => RELEASE_DIRECTION,
          "source_key" => fence.external_source_key,
          "source_connection_uuid" => source&.connection_uuid,
          "native_effective_on" => fence.native_effective_on.iso8601,
          "activation_generation" => fence.activation_generation,
          "fence_nonce" => fence.fence_nonce,
          "native_writer_fenced" => true,
          "native_fenced_at" => fence.native_fenced_at&.iso8601,
          "native_in_flight" => native_inventory.slice("open_shifts", "unclosed_native_periods", "uncovered_native_shifts"),
          "released_at" => now.iso8601
        }
        payload["checksum"] = checksum(payload)
        signature = sign(source, payload["checksum"])
        payload["signature"] = signature if signature
        canonical_release(payload)
      end

      # The release with its keys in one fixed (sorted) order, at every level.
      # jsonb reorders object keys when it stores the issued release, so both
      # the first response and a replay go through this and serialize to the
      # same bytes. The checksum is over the canonical form, so it is unchanged.
      def canonical_release(payload)
        TimeTracking::CanonicalPayload.canonicalize(payload)
      end

      def normalize(raw)
        hash = raw.respond_to?(:to_unsafe_h) ? raw.to_unsafe_h : raw
        unless hash.is_a?(Hash)
          raise Error.new("external_proof_missing", "Send the external time source's fence verification.")
        end

        hash.deep_stringify_keys
      end

      def validate_shape!(proof)
        unless proof["contract_version"] == CONTRACT_VERSION && proof["direction"] == DIRECTION
          raise Error.new("external_proof_invalid", "The fence verification is not a version #{CONTRACT_VERSION} activation proof.")
        end
        return if proof["checksum"].to_s.match?(CHECKSUM_FORMAT)

        raise Error.new("external_proof_invalid", "The fence verification needs a SHA-256 checksum.")
      end

      # A proof for an earlier attempt can never satisfy a later one.
      def validate_generation!(proof, fence)
        generation = proof["activation_generation"]
        unless generation.is_a?(Integer)
          raise Error.new("external_proof_invalid", "The fence verification needs the activation generation.")
        end
        return if generation == fence.activation_generation

        if generation < fence.activation_generation
          raise Error.new("stale_fence_generation",
            "This verification belongs to an earlier activation attempt. Start the handshake again.",
            status: :conflict, details: { current_generation: fence.activation_generation, proof_generation: generation })
        end
        raise Error.new("external_proof_mismatch", "The verification names an activation attempt Payroll has not started.",
          details: { current_generation: fence.activation_generation, proof_generation: generation })
      end

      def validate_binding!(proof, fence, source)
        mismatched = []
        mismatched << "native_effective_on" unless proof["native_effective_on"] == fence.native_effective_on.iso8601
        mismatched << "fence_nonce" unless secure_equal?(proof["fence_nonce"], fence.fence_nonce)
        mismatched << "source_key" unless proof["source_key"] == fence.external_source_key
        mismatched << "source_connection_uuid" unless proof["source_connection_uuid"].to_s == source.connection_uuid.to_s
        return if mismatched.empty?

        raise Error.new("external_proof_mismatch", "The verification does not match this activation attempt.",
          details: { mismatched: mismatched })
      end

      def validate_fenced!(proof, fence)
        return if proof["external_writes_fenced"] == true && proof["fenced_from_work_date"] == fence.native_effective_on.iso8601

        raise Error.new("external_writes_not_fenced",
          "The external time source has not confirmed that new writes are fenced from #{fence.native_effective_on.iso8601}.")
      end

      def validate_in_flight!(proof)
        in_flight = proof["in_flight"]
        unaccounted = IN_FLIGHT_CATEGORIES.select do |category|
          entry = in_flight.is_a?(Hash) ? in_flight[category] : nil
          !(entry.is_a?(Hash) && entry["observed"].is_a?(Integer) && entry["accounted"].is_a?(Integer) &&
            entry["observed"] >= 0 && entry["accounted"] == entry["observed"])
        end
        return if unaccounted.empty?

        raise Error.new("external_in_flight_unaccounted",
          "The external time source has in-flight writes it has not accounted for.",
          details: { unaccounted_categories: unaccounted })
      end

      def verify_integrity!(proof, source)
        unless secure_equal?(proof["checksum"], checksum(proof))
          raise Error.new("external_proof_checksum_invalid", "The fence verification checksum does not match its contents.")
        end
        unless source.shared_secret_configured?
          raise Error.new("external_proof_unverifiable",
            "This time source has no shared secret, so its fence verification cannot be authenticated.")
        end
        return if secure_equal?(proof["signature"], sign(source, proof["checksum"]))

        raise Error.new("external_proof_signature_invalid", "The fence verification signature is missing or invalid.")
      end

      def parse_time!(value, name, now)
        time = Time.iso8601(value.to_s)
        raise ArgumentError if time > now + MAX_CLOCK_SKEW

        time
      rescue ArgumentError
        raise Error.new("external_proof_invalid", "The fence verification needs a valid #{name} time that is not in the future.")
      end

      def secure_equal?(left, right)
        left = left.to_s
        right = right.to_s
        left.present? && left.bytesize == right.bytesize && ActiveSupport::SecurityUtils.secure_compare(left, right)
      end
    end
  end
end
