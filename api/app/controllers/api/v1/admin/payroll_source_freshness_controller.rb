# frozen_string_literal: true

module Api
  module V1
    module Admin
      # Shows whether a pay run's native time still matches what was approved
      # or committed, and records an approved late-correction plan (p2.10).
      class PayrollSourceFreshnessController < BaseController
        include Auditable

        audit_actions :create_disposition
        before_action :set_pay_period

        # GET /api/v1/admin/pay_periods/:pay_period_id/source_freshness
        def show
          response.headers["Cache-Control"] = "private, no-store"
          render json: { source_freshness: PayrollSourceFreshness.new(@pay_period).status_payload }
        end

        # POST /api/v1/admin/pay_periods/:pay_period_id/source_freshness/dispositions
        def create_disposition
          if Current.view_as_grant.present?
            return render json: { error: "Exit Sign in as before approving a late-correction plan." }, status: :forbidden
          end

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

        private

        def set_pay_period
          @pay_period = PayPeriod.where(company_id: current_company_id).find(params[:pay_period_id])
        rescue ActiveRecord::RecordNotFound
          render json: { error: "Pay period not found" }, status: :not_found
        end
      end
    end
  end
end
