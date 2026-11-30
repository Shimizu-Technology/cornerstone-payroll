# frozen_string_literal: true

module RemittanceSettlements
  class Withdraw
    class Error < StandardError; end

    REASONS = %w[entered_in_error duplicate returned not_for_this_period].freeze

    def self.call(company:, actor:, settlement_id:, reason:)
      Current.prevent_view_as_side_effects!
      raise Error, "Choose a reason for withdrawing this proof" unless reason.in?(REASONS)

      Company.transaction(requires_new: true) do
        Company.lock.find(company.id)
        ModuleSwitch.with_open!(company, RemittanceSettlement::SWITCH_KEY) do |activation|
          settlement = RemittanceSettlement.current.unapplied.where(company_id: company.id).lock.find(settlement_id)
          if settlement.applications.active.exists?
            raise Error, "Void the applied payment record before withdrawing its proof"
          end

          withdrawn = settlement.dup
          withdrawn.assign_attributes(withdrawn_at: Time.current, withdrawal_reason: reason, recorded_by: actor,
            module_switch: activation, idempotency_key: SecureRandom.uuid, request_fingerprint: nil,
            review_message: nil, issued_reservation_id: nil)
          withdrawn.save!
          settlement.update!(superseded_by: withdrawn)
          AuditLog.record!(user: actor, company_id: company.id, organization_id: company.organization_id,
            action: "remittance_settlements#withdrawn", record_type: "RemittanceSettlement", record_id: withdrawn.id,
            event_category: "activity", metadata: { settlement_id: settlement.id, reason: })
        end
      end
    end
  end
end
