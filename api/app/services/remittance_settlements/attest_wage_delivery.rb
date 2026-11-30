# frozen_string_literal: true

module RemittanceSettlements
  class AttestWageDelivery
    class Error < StandardError; end

    def self.call(company:, actor:, pay_period_id:, delivered_on:, basis:, note: nil)
      Current.prevent_view_as_side_effects!
      Company.transaction(requires_new: true) do
        Company.lock.find(company.id)
        ModuleSwitch.with_open!(company, RemittanceSettlement::SWITCH_KEY) do |activation|
          period = PayPeriod.reportable_committed.where(company_id: company.id).lock.find(pay_period_id)
          date = Date.iso8601(delivered_on.to_s)
          unless date.between?(period.start_date, PayrollBusinessClock.today)
            raise Error, "Delivery date must be between the start of the payroll period and today"
          end

          scope = WageDeliveryAttestation.where(company_id: company.id, pay_period_id: period.id)
          previous = scope.current.lock.first
          attestation = scope.new(delivered_on: date, basis:, note:, attested_by: actor, module_switch: activation)
          if previous
            attestation.id = WageDeliveryAttestation.with_connection do |connection|
              sequence = connection.quote(WageDeliveryAttestation.sequence_name)
              connection.select_value("SELECT nextval(#{sequence})")
            end
            previous.update!(superseded_by_id: attestation.id)
          end
          attestation.save!
          AuditLog.record!(user: actor, company_id: company.id, organization_id: company.organization_id,
            action: "wage_delivery_attestations#recorded", record_type: "WageDeliveryAttestation", record_id: attestation.id,
            event_category: "activity", metadata: { pay_period_id: period.id, delivered_on: date, basis:, superseded_id: previous&.id })
          attestation
        end
      end
    rescue Date::Error
      raise Error, "Enter a valid delivery date"
    end
  end
end
