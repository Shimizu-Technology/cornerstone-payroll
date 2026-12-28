# frozen_string_literal: true

module RemittanceSettlements
  class VoidPaymentRecord
    def self.call(payment:, actor:, reason:, released_reason:, confirmed_destroyed_or_unsent: false, expected_check_number: CheckActionReview::UNSPECIFIED)
      Current.prevent_view_as_side_effects!
      NonEmployeeCheck.transaction(requires_new: true) do
        # The check write lock (organization, company, pay period) before the
        # payment row: voiding is a check write, and an organization transfer
        # takes the organization before the company.
        payment.lock_check_write!
        payment.lock!
        CheckActionReview.verify!(payment, expected_check_number)
        applications = payment.remittance_settlement_applications.active.order(:id).lock.to_a
        if applications.empty?
          if payment.issued_reservation_with_unresolved_proof? && confirmed_destroyed_or_unsent
            payment.void!(reason:, confirmed_destroyed_or_unsent:)
            AuditLog.record!(user: actor, company_id: payment.company_id, organization_id: payment.company.organization_id,
              action: "non_employee_checks#void_duplicate_reservation", record_type: "non_employee_checks",
              record_id: payment.id, event_category: "activity", metadata: { reason:, confirmed_destroyed_or_unsent: true })
            next true
          end
          payment.void!(reason:)
          next false
        end

        unless RemittanceSettlementApplication::RELEASE_REASONS.include?(released_reason)
          raise ArgumentError, "Choose whether the money stayed with the recipient or was returned or never sent"
        end

        if released_reason == "bookkeeping_reallocation" && payment.payment_method == "check"
          raise ArgumentError, "If the recipient credited this Payroll check differently, ask them to correct it. Keep the issued payment record."
        end

        settlements = RemittanceSettlement.where(company_id: payment.company_id, id: applications.map(&:settlement_id))
          .order(:id).lock.to_a
        applications.each { |application| application.release!(reason: released_reason, actor:) }
        payment.void!(reason:)
        if released_reason == "payment_returned"
          settlements.each do |settlement|
            unless settlement.applications.active.empty?
              raise ArgumentError, "Resolve the settlement's other applied payments before marking it returned"
            end
            returned = settlement.dup
            returned.assign_attributes(returned_at: Time.current, idempotency_key: SecureRandom.uuid, recorded_by: actor,
              module_switch_id: nil, review_message: nil, issued_reservation_id: nil, request_fingerprint: nil)
            returned.save!
            settlement.update!(superseded_by: returned)
          end
        end

        AuditLog.record!(user: actor, company_id: payment.company_id, organization_id: payment.company.organization_id,
          action: "non_employee_checks#void_payment_record", record_type: "non_employee_checks", record_id: payment.id,
          event_category: "activity", metadata: { settlement_ids: settlements.map(&:id), reason:, released_reason: })
        true
      end
    end
  end
end
