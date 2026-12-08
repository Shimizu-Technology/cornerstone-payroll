# frozen_string_literal: true

module Api
  module V1
    module Admin
      # Shows whether a pay run's native time still matches what was approved
      # or committed, records an approved late-correction plan, and links the
      # payroll that pays a plan (p2.10).
      class PayrollSourceFreshnessController < BaseController
        include Auditable
        include RecentVerification

        audit_actions :create_disposition, :create_delivery
        before_action :prevent_caching
        before_action :set_pay_period
        before_action :refuse_impersonation, only: %i[create_disposition create_delivery]

        # GET /api/v1/admin/pay_periods/:pay_period_id/source_freshness
        def show
          render json: { source_freshness: PayrollSourceFreshness.new(@pay_period).status_payload }
        end

        # POST /api/v1/admin/pay_periods/:pay_period_id/source_freshness/dispositions
        def create_disposition
          service = PayrollSourceFreshness.new(@pay_period)
          disposition = service.record_disposition!(
            actor: current_user,
            expected_source_digest: params.require(:expected_source_digest),
            paying_path: params.require(:paying_path),
            deliver_by: params.require(:deliver_by),
            reason: params.require(:reason),
            target_pay_period_id: params[:target_pay_period_id]
          )
          render json: {
            disposition_id: disposition.id,
            source_freshness: PayrollSourceFreshness.new(@pay_period.reload).status_payload
          }, status: :created
        rescue ActionController::ParameterMissing => e
          render json: { error: "Missing #{e.param.to_s.humanize(capitalize: false)}." }, status: :unprocessable_entity
        rescue PayrollSourceFreshness::StaleError => e
          render json: { error: e.message, code: e.code, details: e.details }, status: :conflict
        rescue PayrollSourceFreshness::InvalidDisposition => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        # POST /api/v1/admin/pay_periods/:pay_period_id/source_freshness/dispositions/:disposition_id/deliveries
        def create_delivery
          delivery = PayrollSourceFreshness.new(@pay_period).link_delivery!(
            actor: current_user,
            disposition_id: params[:disposition_id],
            target_pay_period_id: params.require(:target_pay_period_id)
          )
          render json: {
            delivery_id: delivery.id,
            source_freshness: PayrollSourceFreshness.new(@pay_period.reload).status_payload
          }, status: :created
        rescue ActionController::ParameterMissing
          render json: { error: "Choose the payroll that pays this change." }, status: :unprocessable_entity
        rescue PayrollSourceFreshness::InvalidDisposition => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        private

        def prevent_caching
          response.headers["Cache-Control"] = "private, no-store"
        end

        def set_pay_period
          @pay_period = PayPeriod.where(company_id: current_company_id).find(params[:pay_period_id])
        rescue ActiveRecord::RecordNotFound
          render json: { error: "Pay period not found" }, status: :not_found
        end

        def refuse_impersonation
          return unless impersonated_session?

          render json: { error: "Exit Sign in as before changing a late-correction plan." }, status: :forbidden
        end
      end
    end
  end
end
