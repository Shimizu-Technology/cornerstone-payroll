# frozen_string_literal: true

module Api
  module V1
    module Admin
      class RemittanceRecordingsController < BaseController
        rescue_from ModuleSwitch::Off do
          render json: { error: "Remittance recording is off for this client" }, status: :not_found
        end
        rescue_from ActionController::ParameterMissing, ActiveRecord::RecordInvalid,
                    RemittanceSettlements::RecordRemittanceService::Error, RemittanceSettlements::AttestWageDelivery::Error,
                    RemittanceSettlements::Withdraw::Error,
                    PayrollLiabilityCheckAllocationService::Error do |error|
          render json: { error: error.message }, status: :unprocessable_entity
        end
        rescue_from RemittanceSettlements::RecordRemittanceService::PayRunOnHold do |error|
          render json: { error: error.message, code: error.code, pay_period_id: error.pay_period_id }.compact,
            status: :unprocessable_entity
        end
        rescue_from RemittanceSettlements::RecordRemittanceService::DuplicateReceipt do |error|
          render json: { error: error.message, code: "duplicate_remittance_receipt", settlement_id: error.settlement_id,
            recorded_on: error.recorded_on, can_apply_reviewed_duplicate: error.can_apply_reviewed_duplicate }, status: :conflict
        end

        def show
          page = Integer(params.fetch(:page, "1").to_s, 10, exception: false)
          unless page&.between?(1, 1000)
            return render json: { error: "Choose a valid page" }, status: :unprocessable_entity
          end

          proof_scope = RemittanceSettlement.current.where(company_id: current_company_id)
          unless ModuleSwitch.on?(current_company, RemittanceSettlement::SWITCH_KEY)
            return show_unresolved_proof(proof_scope.unapplied, page)
          end

          company_id = current_company_id
          recent = PayrollBusinessClock.today - 90
          # Settled payrolls remain selectable for attaching receipts.
          posted_periods = PayrollLiabilityPosting.source_postings.where(company_id:)
            .where.not(id: PayrollLiabilityPosting.reversals.select(:source_posting_id)).select(:pay_period_id)
          period_scope = PayPeriod.reportable_committed.where(company_id:)
          periods = page_of(period_scope.where(pay_date: recent..).or(period_scope.where(id: posted_periods))
            .order(pay_date: :desc, id: :desc), page)
          attestations = WageDeliveryAttestation.current.where(company_id:, pay_period_id: periods.map(&:id)).index_by(&:pay_period_id)
          open_payments = NonEmployeeCheck.active.where(company_id:, paid_at: nil)
          payments = page_of(open_payments.where(id: PayrollLiabilityCheckAllocation.where(company_id:).select(:non_employee_check_id))
            .or(open_payments.where(auto_generated_type: "fit_deposit"))
            .includes(payroll_liability_check_allocations: { payroll_liability_entry: :payroll_liability_posting }).order(:id), page)
          instruments = page_of(NonEmployeeCheck.active.where(company_id:, id: CheckCatchUp.current.where(company_id:)
            .where.not(pay_period_id: nil).select(:non_employee_check_id))
            .where.not(id: RemittanceSettlementApplication.where(company_id:).select(:non_employee_check_id))
            .includes(:current_catch_up).order(:id), page)
          settlements = page_of(proof_scope.where(settled_on: recent..).or(proof_scope.unapplied)
            .includes(:applications).order(id: :desc), page)
          more = [ periods, payments, instruments, settlements ].any? { |rows| rows.length > PAGE_SIZE }
          render json: {
            withdraw_only: false,
            next_page: (page + 1 if more),
            periods: periods.first(PAGE_SIZE).map do |period|
              { id: period.id, start_date: period.start_date, end_date: period.end_date,
                delivered_on: attestations[period.id]&.delivered_on }
            end,
            # A catch-up reversed between the two preload queries leaves no
            # current catch-up; leave that check out.
            catch_up_instruments: instruments.first(PAGE_SIZE).filter_map do |check|
              next unless check.current_catch_up

              { id: check.id, pay_period_id: check.current_catch_up.pay_period_id, amount: check.amount,
                check_number: check.check_number, requires_verification: check.check_number.blank? }
            end,
            reservations: payments.first(PAGE_SIZE).map do |payment|
              payment.as_json(only: %i[id payable_to amount check_number payment_method prepared_at printed_at auto_generated_type pay_period_id]).merge(
                lines: payment.payroll_liability_check_allocations.map do |allocation|
                  entry = allocation.payroll_liability_entry
                  { pay_period_id: entry.payroll_liability_posting.pay_period_id, category: entry.category, amount: allocation.amount }
                end)
            end,
            settlements: settlements.first(PAGE_SIZE).map { |settlement| settlement_payload(settlement) }
          }
        end

        def create
          input = params.require(:settlement).permit(:authority, :payer, :payer_name, :method, :reference,
            :amount, :settled_on, :evidence_kind, :verification_source, :idempotency_key, :note, :replace,
            :supersedes_id, :instrument_check_id, :confirm_duplicate_id, :apply_reviewed_duplicate, reservation_ids: [],
            intended_allocation: %i[pay_period_id category amount]).to_h.deep_symbolize_keys
          options = input.extract!(:replace, :supersedes_id, :instrument_check_id, :reservation_ids,
            :confirm_duplicate_id, :apply_reviewed_duplicate)
          result = RemittanceSettlements::RecordRemittanceService.new(company: current_company, actor: current_user,
            evidence: input, **options).call
          skip_default_audit_log!
          render json: { settlement: settlement_payload(result.settlement), review_message: result.review_message }, status: :created
        end

        def withdraw
          input = params.require(:withdrawal).permit(:settlement_id, :reason)
          input.require(%i[settlement_id reason])
          RemittanceSettlements::Withdraw.call(company: current_company, actor: current_user, **input.to_h.symbolize_keys)
          skip_default_audit_log!
          head :no_content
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

        PAGE_SIZE = 50

        def page_of(scope, page)
          scope.offset((page - 1) * PAGE_SIZE).limit(PAGE_SIZE + 1).to_a
        end

        def show_unresolved_proof(scope, page)
          settlements = page_of(scope.includes(:applications).order(id: :desc), page)
          raise ModuleSwitch::Off if settlements.empty? && page == 1

          render json: {
            withdraw_only: true,
            next_page: (page + 1 if settlements.length > PAGE_SIZE),
            periods: [],
            reservations: [],
            catch_up_instruments: [],
            settlements: settlements.first(PAGE_SIZE).map { |settlement| settlement_payload(settlement) }
          }
        end

        def settlement_payload(settlement)
          active = settlement.applications.select { |application| application.state == "active" }
          settlement.as_json(only: %i[id authority payer payer_name amount settled_on method reference
            evidence_kind verification_source intended_allocation note]).merge(
              unapplied_amount: settlement.superseded_by_id || settlement.returned_at || settlement.withdrawn_at ? 0 : settlement.amount - active.sum(&:amount),
              can_withdraw: active.empty? && settlement.superseded_by_id.nil? && !settlement.returned_at && !settlement.withdrawn_at,
              payment_ids: active.map(&:non_employee_check_id),
              instrument_check_id: settlement.instrument_check_id,
              review_message: settlement.review_message
            )
        end
      end
    end
  end
end
