# frozen_string_literal: true

module Timekeeping
  module Retirement
    # Extends a retired check's bank stop payment (p5.04, #901). Proof is
    # append-only, so a renewal is a new row naming the proof it extends, for
    # the same paycheck, check number and cents, with a new expiry; nothing
    # is changed. It is checked against that prior proof, not the paycheck's
    # current check number, so it works after the check was reissued under a
    # new number. Same locks, gate, authority and replay as every proof write.
    class StopPaymentRenewalService
      FINAL_DISPOSITION = "stop_payment_renewed"
      AUDIT_ACTION = "detached_stop_payment_renewal"

      Refusal = DetachedInstrumentRetirementPolicy::Refusal

      def initialize(payroll_item:, actor:, params:, ip_address: nil)
        @item = payroll_item
        @actor = actor
        @ip_address = ip_address
        @request = NonClearingProofRequest.new(operation_kind: CheckNonClearingProof::RENEWAL, **params.to_h.symbolize_keys)
      end

      def call
        DetachedProofWrite.call(item: @item, actor: @actor, request: @request) do |user, company, digest|
          renew!(user, company, digest)
        end
      end

      private

      def renew!(user, company, digest)
        DetachedProofWrite.require_lock!(@item)
        prior = CheckNonClearingProof.where(id: @request.prior_proof_id, company_id: company.id, payroll_item_id: @item.id).first
        unless prior && prior.normalized_check_number == @request.normalized_check_number &&
            prior.original_amount_cents == @request.original_amount_cents
          raise Refusal, "A renewal must extend proof of the same check, number and amount"
        end
        if CheckNonClearingProof.exists?(company_id: company.id, prior_proof_id: prior.id)
          raise Refusal, "This stop payment was already renewed. Renew the latest one."
        end
        unless @request.stop_payment?
          raise Refusal, "Renew a stop payment with the bank's stop-payment confirmation"
        end
        snapshot = DetachedProofWrite.snapshot_for(@request, company)
        DetachedInstrumentRetirementPolicy.verify_snapshot!(@item, snapshot)
        if DetachedInstrumentRetirementPolicy.cleared?(@item, prior.normalized_check_number)
          raise Refusal, "The original check already cleared"
        end

        audit = AuditLog.record!(user: user, company_id: company.id, action: AUDIT_ACTION, record_type: "PayrollItem",
          record_id: @item.id, metadata: DetachedProofWrite.audit_metadata(@request, digest), ip_address: @ip_address)
        CheckNonClearingProof.create!(
          DetachedProofWrite.proof_attributes(@request, item: @item, user: user, company: company, digest: digest,
            original_check_number: prior.original_check_number).merge(
            result_payload: DetachedProofWrite.result_payload(@request, user: user, final_disposition: FINAL_DISPOSITION,
              original_check_number: prior.original_check_number, audit_log_id: audit.id)
          )
        )
      end
    end
  end
end
