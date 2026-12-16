# frozen_string_literal: true

module Timekeeping
  module Retirement
    # A historical financial correction of a legacy AIRE payroll while the
    # prior timekeeping service is detached (p5.04, #901): the ordinary
    # whole-payroll void and corrective run, with local evidence standing in
    # for AIRE's receipts. Dark: DetachedCheckCorrectionGate.
    #
    # 1. record_void_proof! records, for each paycheck that still has a check,
    #    verified bank non-clearing proof bound to that exact check, before
    #    the whole-payroll void may release its obligation
    #    (PayrollRevisionPaymentPreflight and PayrollItem#void! require it).
    # 2. The corrective run commits through TimeTracking::FinancialCorrectionService,
    #    which, for a detached source, takes the predecessor's void from
    #    local_void_evidence! and records each corrected-hours link with a
    #    local acceptance receipt (local_acceptance), with no AIRE outbox row.
    # 3. Its checks are released only after OfflineReceiptVerifier checks
    #    that receipt, and while the predecessor's proof still blocks
    #    presentment.
    #
    # v1 is narrow: one retired source, exact unchanged direct allocations,
    # one predecessor per paycheck; manual, mixed, partial or changed work
    # fails closed.
    class DetachedFinancialCorrectionService
      FINAL_DISPOSITION = "original_check_retired_for_whole_payroll_void"
      AUDIT_ACTION = "detached_whole_payroll_void_proof"

      Refusal = DetachedInstrumentRetirementPolicy::Refusal
      LocalVoidEvidence = Data.define(:event_id, :id, :detail)

      # Whether corrected-hours work on this source runs detached: the gate
      # is on for the company and the AIRE source is retired with its
      # installation identity pinned.
      def self.detached_source?(source, company)
        DetachedCheckCorrectionGate.flag_on? && !source.active? && source.source_type == "aire_services" &&
          source.remote_identity_pinned? && DetachedCheckCorrectionGate.enabled_for?(company)
      end

      # The predecessor's void, from local evidence only. An instrumented
      # predecessor needs its whole-payroll proof, still blocking
      # presentment, created before the whole-payroll void, plus its exact
      # original receipt; a zero-net statement needs no instrument at all.
      # Either needs the actual whole-payroll void_initiated audit.
      def self.local_void_evidence!(allocation, predecessor, error_class:)
        period = predecessor.pay_period
        voids = PayPeriodCorrectionEvent.where(company_id: predecessor.company_id, action_type: "void_initiated").select do |event|
          (event.resulting_pay_period_id || event.pay_period_id) == period.id
        end
        raise error_class, "The prior whole-payroll void audit is missing or ambiguous" unless period.voided? && voids.one?

        void_event = voids.first
        if TimeTracking::FinancialCorrectionService.instrumentless?(predecessor)
          return LocalVoidEvidence.new(event_id: "detached_instrumentless_void:#{void_event.id}:item:#{predecessor.id}", id: nil,
            detail: { "kind" => "instrumentless", "void_event_id" => void_event.id })
        end

        proof = CheckNonClearingProof.retiring(predecessor, predecessor.check_number)
          .where(operation_kind: CheckNonClearingProof::WHOLE_PAYROLL_VOID).order(:id).last
        policy = DetachedInstrumentRetirementPolicy
        unless proof && proof.created_at <= void_event.created_at && proof.original_amount_cents == policy.cents(predecessor.net_pay) &&
            proof.active_on?(PayrollBusinessClock.today) && !policy.cleared?(predecessor, proof.normalized_check_number)
          raise error_class, "The prior check needs active bank non-clearing proof recorded before the whole-payroll void"
        end
        receipt = TimeTracking::PaymentCancellationBridge.original_receipt(predecessor, allocation, predecessor.check_number)
        snapshot = proof.external_workforce_snapshot
        unless receipt && policy.receipt_matches?(receipt, allocation, predecessor) && policy.installation_matches?(allocation) &&
            (receipt.delivered_at.present? || policy.snapshot_corroborates?(snapshot, receipt, predecessor))
          raise error_class, "The prior check's exact AIRE receipt is missing"
        end
        LocalVoidEvidence.new(event_id: "detached_void_proof:#{proof.id}:void_event:#{void_event.id}", id: nil,
          detail: { "kind" => "non_clearing_proof", "proof_id" => proof.id, "void_event_id" => void_event.id,
                    "original_receipt_event_id" => receipt.event_id })
      end

      # The local acceptance receipt recorded with a detached corrected-hours
      # link, in place of AIRE's. snapshot: the proof's, or else the company's
      # newest verified AIRE snapshot.
      def self.local_acceptance(payload:, predecessor:, evidence:, actor:, company:, error_class:)
        raise error_class, "A payroll admin must commit a detached correction" unless actor && actor.organization_id == company.organization_id

        proof = evidence.detail["proof_id"] && CheckNonClearingProof.find_by(id: evidence.detail["proof_id"], company_id: company.id)
        snapshot = proof&.external_workforce_snapshot ||
          ExternalWorkforceSnapshot.where(company_id: company.id, source_system: CheckNonClearingProof::SOURCE_SYSTEM, status: "verified")
            .order(:id).last
        raise error_class, "A verified retained AIRE snapshot is required" unless snapshot&.status == "verified"

        {
          "mode" => OfflineReceiptVerifier::LOCAL_MODE, "contract" => OfflineReceiptVerifier::LOCAL_CONTRACT,
          "request_digest" => TimeTracking::CanonicalPayload.checksum(payload), "snapshot_id" => snapshot.id,
          "snapshot_bundle_sha256" => snapshot.bundle_sha256,
          "predecessor_void_evidence" => evidence.detail.merge("evidence_id" => evidence.event_id,
            "predecessor_payroll_item_id" => predecessor.id.to_s),
          "accepted_by_user_id" => actor.id, "accepted_at" => Time.current.utc.iso8601(6)
        }
      end

      def initialize(payroll_item:, actor:, params:, ip_address: nil)
        @item = payroll_item
        @actor = actor
        @ip_address = ip_address
        @request = NonClearingProofRequest.new(operation_kind: CheckNonClearingProof::WHOLE_PAYROLL_VOID, **params.to_h.symbolize_keys)
      end

      # Organization FOR SHARE first, the mode the whole-payroll void takes,
      # so the check write lock never asks to upgrade it.
      def record_void_proof!
        DetachedProofWrite.call(item: @item, actor: @actor, request: @request, organization_share: true) do |user, company, digest|
          record!(user, company, digest)
        end
      end

      private

      def record!(user, company, digest)
        item = @item
        snapshot = DetachedProofWrite.snapshot_for(@request, company)
        rows = DetachedInstrumentRetirementPolicy.verify_eligible!(item, snapshot: snapshot)
        DetachedProofWrite.verify_instrument!(@request, item)
        DetachedInstrumentRetirementPolicy.verify_original_receipts!(item, rows, snapshot)

        audit = AuditLog.record!(user: user, company_id: company.id, action: AUDIT_ACTION, record_type: "PayrollItem",
          record_id: item.id, metadata: DetachedProofWrite.audit_metadata(@request, digest), ip_address: @ip_address)
        CheckNonClearingProof.create!(
          DetachedProofWrite.proof_attributes(@request, item: item, user: user, company: company, digest: digest).merge(
            result_payload: DetachedProofWrite.result_payload(@request, user: user, final_disposition: FINAL_DISPOSITION,
              audit_log_id: audit.id)
          )
        )
      end
    end
  end
end
