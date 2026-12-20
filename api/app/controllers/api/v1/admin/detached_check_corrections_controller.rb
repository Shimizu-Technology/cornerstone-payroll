# frozen_string_literal: true

module Api
  module V1
    module Admin
      # Check corrections on legacy AIRE paychecks while the prior timekeeping
      # service is detached (p5.04, #901). Dark: every action answers 404
      # unless DetachedCheckCorrectionGate is on for the company, and each
      # service checks the gate and the actor's authority again under its
      # locks before it reads or writes anything.
      #
      #   POST /payroll_items/:payroll_item_id/detached_check_corrections/reissue
      #   POST /payroll_items/:payroll_item_id/detached_check_corrections/whole_payroll_void_proof
      #   POST /payroll_items/:payroll_item_id/detached_check_corrections/stop_payment_renewal
      #
      # Body: the proof fields (Timekeeping::Retirement::NonClearingProofRequest::FIELDS).
      class DetachedCheckCorrectionsController < BaseController
        before_action :set_payroll_item
        before_action :require_gate!

        def reissue
          outcome = Timekeeping::Retirement::DetachedCheckReissueService.new(
            payroll_item: @payroll_item, actor: current_user, params: proof_params, ip_address: request.remote_ip
          ).call
          render_outcome(outcome)
        end

        def whole_payroll_void_proof
          outcome = Timekeeping::Retirement::DetachedFinancialCorrectionService.new(
            payroll_item: @payroll_item, actor: current_user, params: proof_params, ip_address: request.remote_ip
          ).record_void_proof!
          render_outcome(outcome)
        end

        def stop_payment_renewal
          outcome = Timekeeping::Retirement::StopPaymentRenewalService.new(
            payroll_item: @payroll_item, actor: current_user, params: proof_params, ip_address: request.remote_ip
          ).call
          render_outcome(outcome)
        end

        rescue_from Timekeeping::Retirement::DetachedCheckCorrectionGate::Refused do |error|
          render json: { error: error.message }, status: :forbidden
        end

        rescue_from Timekeeping::Retirement::DetachedProofWrite::IdempotencyConflict do |error|
          render json: { error: error.message }, status: :conflict
        end

        rescue_from ArgumentError, ActiveRecord::RecordInvalid do |error|
          message = error.is_a?(ActiveRecord::RecordInvalid) ? error.record.errors.full_messages.to_sentence : error.message
          render json: { error: message }, status: :unprocessable_entity
        end

        # The database's proof guard refused the row: report it without SQL.
        rescue_from ActiveRecord::StatementInvalid do |error|
          raise error unless error.cause.is_a?(PG::CheckViolation) || error.cause.is_a?(PG::UniqueViolation)

          render json: { error: "The bank proof does not match this check's record. Refresh and review it." }, status: :unprocessable_entity
        end

        private

        def set_payroll_item
          @payroll_item = PayrollItem.find_by(id: params[:payroll_item_id], company_id: current_company_id)
          render json: { error: "Payroll item not found" }, status: :not_found unless @payroll_item
        end

        def require_gate!
          return if Timekeeping::Retirement::DetachedCheckCorrectionGate.enabled_for?(@payroll_item.company)

          render json: { error: "Not found" }, status: :not_found
        end

        def proof_params
          fields = Timekeeping::Retirement::NonClearingProofRequest::FIELDS
          params.slice(*fields).permit(*fields).to_h.symbolize_keys
        end

        def render_outcome(outcome)
          skip_default_audit_log!
          render json: { result: outcome.payload, replayed: outcome.replayed },
            status: outcome.replayed ? :ok : :created
        end
      end
    end
  end
end
