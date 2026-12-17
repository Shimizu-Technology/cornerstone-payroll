# frozen_string_literal: true

module Timekeeping
  module Retirement
    # Retires a legacy AIRE paper check with verified bank non-clearing proof
    # and issues its replacement for exactly the same pay (p5.04, #901), while
    # the prior timekeeping service is detached. Dark: DetachedCheckCorrectionGate.
    #
    # Under DetachedProofWrite's locks, after the gate, authority and replay
    # lookup, in this order and never with an update to the proof:
    #   eligibility and receipts -> the original's "voided" event -> the
    #   replacement number -> the replacement's "reprinted" event -> the audit
    #   log -> the append-only proof with its complete result -> the paycheck's
    #   new check number.
    # The proof is inserted while the paycheck still carries the original
    # number, so the database's insert guard checks the instrument itself.
    # Pay, taxes and hours never change; the payroll obligation and its
    # reserved AIRE hours stay with this paycheck (no AIRE receipt is sent).
    # Any failure rolls everything back, the reserved number included.
    class DetachedCheckReissueService
      FINAL_DISPOSITION = "original_check_retired_replacement_issued"
      AUDIT_ACTION = "detached_check_reissue"

      Refusal = DetachedInstrumentRetirementPolicy::Refusal

      def initialize(payroll_item:, actor:, params:, ip_address: nil)
        @item = payroll_item
        @actor = actor
        @ip_address = ip_address
        @request = NonClearingProofRequest.new(operation_kind: CheckNonClearingProof::REISSUE, **params.to_h.symbolize_keys)
      end

      def call
        DetachedProofWrite.call(item: @item, actor: @actor, request: @request) do |user, company, digest|
          reissue!(user, company, digest)
        end
      end

      private

      def reissue!(user, company, digest)
        item = @item
        DetachedProofWrite.require_lock!(item)
        raise Refusal, "Check actions are only available for committed pay periods" unless item.pay_period.committed?

        snapshot = DetachedProofWrite.snapshot_for(@request, company)
        rows = DetachedInstrumentRetirementPolicy.verify_eligible!(item, snapshot: snapshot)
        DetachedProofWrite.verify_instrument!(@request, item)
        DetachedInstrumentRetirementPolicy.verify_original_receipts!(item, rows, snapshot)

        original = item.check_number
        void_event = item.check_events.create!(
          user: user, event_type: "voided", check_number: original, reason: @request.reason,
          evidence_reference: @request.evidence_reference.first(200),
          details: { payroll_obligation_retained: true, payment_delivery_change: false, original_check_cancelled: false,
                     non_clearing_proof_kind: @request.proof_kind },
          ip_address: @ip_address
        )
        replacement = @request.replacement_check_number ? reserve_requested!(company, original) : company.next_check_number!
        reprint_event = item.check_events.create!(
          user: user, event_type: "reprinted", check_number: replacement,
          reason: "Reissued replacement for retired check ##{original}: #{@request.reason}", ip_address: @ip_address
        )
        audit = AuditLog.record!(user: user, company_id: company.id, action: AUDIT_ACTION, record_type: "PayrollItem",
          record_id: item.id, metadata: DetachedProofWrite.audit_metadata(@request, digest).merge(replacement_check_number: replacement),
          ip_address: @ip_address)
        proof = CheckNonClearingProof.create!(
          DetachedProofWrite.proof_attributes(@request, item: item, user: user, company: company, digest: digest,
            original_check_number: original).merge(
            replacement_check_number: replacement,
            result_payload: DetachedProofWrite.result_payload(@request, user: user, final_disposition: FINAL_DISPOSITION,
              original_check_number: original, replacement_check_number: replacement, void_check_event_id: void_event.id,
              reprint_check_event_id: reprint_event.id, audit_log_id: audit.id)
          )
        )
        item.update!(
          reprint_of_check_number: original, check_number: replacement, check_printed_at: nil, check_print_count: 0,
          check_prepared_at: nil, check_prepared_source_updated_at: nil
        )
        proof
      end

      # The same rules as a reprint's chosen number: all digits, in range, not
      # the original by identity, and not in use or retired for the company.
      def reserve_requested!(company, original)
        number = @request.replacement_check_number
        raise Refusal, "Replacement check number must be numeric" unless number.match?(/\A\d+\z/)
        raise Refusal, "Replacement check number must be between 1 and 9,999,999" unless number.to_i.between?(1, 9_999_999)
        raise Refusal, "Replacement check number must be different from the original check number" if CheckNumberIdentity.same?(number, original)

        case company.check_number_conflicts([ number ], excluding_payroll_item_ids: [ @item.id ])[number]
        when :retired then raise Refusal, Company.retired_check_number_message(number)
        when :payroll, :standalone then raise Refusal, "Check number #{number} is already in use for this company"
        end
        company.update!(next_check_number: number.to_i + 1) if number.to_i + 1 > company.next_check_number.to_i
        number
      end
    end
  end
end
