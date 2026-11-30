# frozen_string_literal: true

module Api
  module V1
    module Admin
      class RemittanceRecordingsController < BaseController
        rescue_from ModuleSwitch::Off do
          render json: { error: "Remittance recording is off for this client" }, status: :not_found
        end
        rescue_from ArgumentError, ActionController::ParameterMissing, ActiveRecord::RecordInvalid,
                    PayrollLiabilityCheckAllocationService::Error do |error|
          render json: { error: error.message }, status: :unprocessable_entity
        end

        def show
          raise ModuleSwitch::Off unless ModuleSwitch.on?(current_company, RemittanceSettlement::SWITCH_KEY)

          company_id = current_company_id
          periods = PayPeriod.reportable_committed.where(company_id:).order(pay_date: :desc, id: :desc)
          attestations = WageDeliveryAttestation.current.where(company_id:).index_by(&:pay_period_id)
          open_payments = NonEmployeeCheck.active.where(company_id:, paid_at: nil)
          payments = open_payments.where(id: PayrollLiabilityCheckAllocation.where(company_id:).select(:non_employee_check_id))
            .or(open_payments.where(auto_generated_type: "fit_deposit"))
            .includes(:payroll_liability_check_allocations).order(:id)
          settlements = RemittanceSettlement.current.where(company_id:).includes(:applications).order(id: :desc)
          render json: {
            periods: periods.map do |period|
              { id: period.id, start_date: period.start_date, end_date: period.end_date,
                delivered_on: attestations[period.id]&.delivered_on }
            end,
            reservations: payments.map do |payment|
              payment.as_json(only: %i[id payable_to amount check_number payment_method printed_at auto_generated_type pay_period_id]).merge(
                entry_ids: payment.payroll_liability_check_allocations.map(&:payroll_liability_entry_id))
            end,
            settlements: settlements.map { |settlement| settlement_payload(settlement) }
          }
        end

        def create
          input = params.require(:settlement).permit(:authority, :payer, :payer_name, :method, :reference,
            :amount, :settled_on, :evidence_kind, :verification_source, :idempotency_key, :note, :replace,
            :supersedes_id, :instrument_check_id, reservation_ids: [],
            intended_allocation: %i[pay_period_id category amount]).to_h.deep_symbolize_keys
          options = input.extract!(:replace, :supersedes_id, :instrument_check_id, :reservation_ids)
          result = RemittanceSettlements::RecordRemittanceService.new(company: current_company, actor: current_user,
            evidence: input, **options).call
          skip_default_audit_log!
          render json: { settlement: settlement_payload(result.settlement), review_message: result.review_message }, status: :created
        end

        def attest
          input = params.require(:attestation).permit(:pay_period_id, :delivered_on, :basis, :note)
          input.require(%i[pay_period_id delivered_on basis])
          attestation = RemittanceSettlements::AttestWageDelivery.call(company: current_company, actor: current_user,
            **input.to_h.symbolize_keys)
          skip_default_audit_log!
          render json: { attestation: attestation.as_json(only: %i[id pay_period_id delivered_on basis]) }, status: :created
        end

        private

        def settlement_payload(settlement)
          active = settlement.applications.select { |application| application.state == "active" }
          settlement.as_json(only: %i[id authority payer payer_name amount settled_on method reference
            evidence_kind verification_source intended_allocation note]).merge(
              unapplied_amount: settlement.superseded_by_id || settlement.returned_at ? 0 : settlement.amount - active.sum(&:amount),
              payment_ids: active.map(&:non_employee_check_id),
              instrument_check_id: settlement.instrument_check_id,
              review_message: settlement.review_message
            )
        end
      end
    end
  end
end
