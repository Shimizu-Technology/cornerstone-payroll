# frozen_string_literal: true

module Timekeeping
  module Retirement
    # The one locked sequence every non-clearing proof write runs (p5.04,
    # #901), in one transaction:
    #
    #   [Organization FOR SHARE, for whole-payroll work] -> CheckWriteLock
    #   (organization, company, pay period) -> the native-time release fence
    #   -> the paycheck's row lock -> the dark gate and the actor's Payroll
    #   authority -> the canonical request digest -> the idempotency lookup
    #   -> the caller's writes.
    #
    # The gate and authority come before the lookup, so a disabled gate or an
    # unauthorized actor can never read a stored result. The lookup comes
    # before any check of the paycheck's current state, so a retry after
    # success replays the stored result even though the check number has
    # since changed. A different request under the same key is a conflict.
    module DetachedProofWrite
      class IdempotencyConflict < StandardError; end

      Outcome = Data.define(:payload, :replayed, :proof)

      module_function

      # Yields (user, company, digest, allocation_ids) under every lock for a
      # first request; the block returns the inserted proof.
      def call(item:, actor:, request:, organization_share: false)
        outcome = nil
        ApplicationRecord.transaction do
          organization_id = Company.where(id: item.company_id).pick(:organization_id)
          OrganizationLock.acquire!(organization_id, mode: "FOR SHARE") if organization_share && organization_id
          CheckWriteLock.lock!(company_id: item.company_id, pay_period_ids: [ item.pay_period_id ])
          item.with_source_release_fence do
            item.lock!
            company = Company.find(item.company_id)
            user = DetachedCheckCorrectionGate.authorize!(company, actor)
            allocation_ids = TimeTrackingEntryAllocation.where(payroll_item_id: item.id).order(:id).pluck(:id)
            digest = request.digest(item: item, allocation_ids: allocation_ids)
            existing = CheckNonClearingProof.find_by(company_id: company.id, idempotency_key: request.idempotency_key)
            if existing
              unless ActiveSupport::SecurityUtils.secure_compare(existing.request_digest, digest)
                raise IdempotencyConflict, "This idempotency key was already used for a different request"
              end

              outcome = Outcome.new(payload: existing.result_payload, replayed: true, proof: existing)
            else
              proof = yield(user, company, digest, allocation_ids)
              outcome = Outcome.new(payload: proof.result_payload, replayed: false, proof: proof)
            end
          end
        end
        outcome
      end

      # The proof's own columns, shared by every operation.
      def proof_attributes(request, item:, user:, company:, digest:)
        {
          company_id: company.id, pay_period_id: item.pay_period_id, payroll_item_id: item.id,
          source_system: CheckNonClearingProof::SOURCE_SYSTEM, external_workforce_snapshot_id: request.external_workforce_snapshot_id,
          confirmed_by_user_id: user.id, operation_kind: request.operation_kind, prior_proof_id: request.prior_proof_id,
          original_check_number: request.original_check_number, normalized_check_number: request.normalized_check_number,
          original_amount_cents: request.original_amount_cents, proof_kind: request.proof_kind,
          pending_presentment_disposition: request.pending_presentment_disposition, evidence_reference: request.evidence_reference,
          destruction_attestation_reference: request.destruction_attestation_reference, confirmed_on: request.confirmed_on,
          stop_payment_expires_on: request.stop_payment_expires_on, reason: request.reason,
          idempotency_key: request.idempotency_key, request_digest: digest
        }
      end

      # The verified retained AIRE snapshot the request names.
      def snapshot_for(request, company)
        ExternalWorkforceSnapshot.find_by(id: request.external_workforce_snapshot_id, company_id: company.id,
          source_system: CheckNonClearingProof::SOURCE_SYSTEM)
      end

      # What a retirement proves about the locked paycheck's current check:
      # the request names it exactly (by identity and exact cents), the proof
      # kind fits its history, and the bank evidence is still in force.
      def verify_instrument!(request, item)
        policy = DetachedInstrumentRetirementPolicy
        unless request.normalized_check_number == CheckNumberIdentity.normalize(item.check_number)
          raise policy::Refusal, "This check's number changed since it was opened. Refresh and try again."
        end
        unless request.original_amount_cents == policy.cents(item.net_pay)
          raise policy::Refusal, "The original amount must be this check's exact net pay in cents"
        end
        verify_kind!(request, item)
      end

      def verify_kind!(request, item)
        policy = DetachedInstrumentRetirementPolicy
        case request.proof_kind
        when CheckNonClearingProof::DESTRUCTION
          delivered = CheckNumberIdentity.matching(item.check_events.deliveries, :check_number, [ request.normalized_check_number ])
          raise policy::Refusal, "A delivered check cannot be proven destroyed by the payer" if delivered.exists?
        when CheckNonClearingProof::STALE_DATED
          issued_on = item.check_date || item.pay_period.pay_date
          if issued_on.nil? || request.confirmed_on < issued_on + CheckNonClearingProof::STALE_AFTER_DAYS
            raise policy::Refusal, "A stale-dated check needs the bank's confirmation at least 180 days after its date"
          end
        end
      end

      def result_payload(request, user:, final_disposition:, **ids)
        {
          "proof_kind" => request.proof_kind, "operation_kind" => request.operation_kind,
          "original_check_number" => request.original_check_number, "normalized_check_number" => request.normalized_check_number,
          "original_amount_cents" => request.original_amount_cents, "replacement_check_number" => ids[:replacement_check_number],
          "void_check_event_id" => ids[:void_check_event_id], "reprint_check_event_id" => ids[:reprint_check_event_id],
          "audit_log_id" => ids[:audit_log_id], "prior_proof_id" => request.prior_proof_id, "actor_user_id" => user.id,
          "final_disposition" => final_disposition, "recorded_at" => Time.current.utc.iso8601(6)
        }
      end

      # Audit metadata: identifiers, kinds and a digest, never a reference's text.
      def audit_metadata(request, digest)
        { operation_kind: request.operation_kind, proof_kind: request.proof_kind,
          pending_presentment_disposition: request.pending_presentment_disposition,
          original_check_number: request.original_check_number, original_amount_cents: request.original_amount_cents,
          confirmed_on: request.confirmed_on.iso8601, stop_payment_expires_on: request.stop_payment_expires_on&.iso8601,
          external_workforce_snapshot_id: request.external_workforce_snapshot_id, prior_proof_id: request.prior_proof_id,
          request_digest: digest }
      end
    end
  end
end
