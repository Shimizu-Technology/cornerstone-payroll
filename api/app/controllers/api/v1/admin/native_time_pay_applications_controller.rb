# frozen_string_literal: true

module Api
  module V1
    module Admin
      # Applies reviewed Payroll time (native timekeeping) to a payable run
      # for a company with dated pay authorization (p2.11). Every other
      # company gets the same 404 as the Native Hours Preview.
      class NativeTimePayApplicationsController < BaseController
        include Auditable
        include RecentVerification

        audit_actions :create
        prepend_before_action :prevent_caching
        before_action :set_pay_period
        before_action :require_phone_clock!
        before_action :refuse_impersonation

        rescue_from Timekeeping::NativePayApply::Error, with: :render_apply_error
        rescue_from Timekeeping::ShiftReview::Error, with: :render_apply_error
        rescue_from ModuleSwitch::Off, with: :render_module_switched_off
        rescue_from ActiveRecord::ReadOnlyError, with: :render_view_as_forbidden

        # GET /api/v1/admin/pay_periods/:pay_period_id/native_time_pay
        def show
          authorize_preview_actor!
          render json: { native_time_pay: Timekeeping::NativePayApply.availability(@pay_period) }
        end

        # POST /api/v1/admin/pay_periods/:pay_period_id/native_time_pay
        def create
          result = Timekeeping::NativePayApply.new(pay_period: @pay_period, actor: current_user,
            hours_write: hours_source_write).apply!(
              idempotency_key: params[:idempotency_key], expected_manifest_digest: params[:expected_manifest_digest]
            )
          render json: {
            replayed: result.replayed,
            application: Timekeeping::NativePayApply.present(result.application),
            native_time_pay: Timekeeping::NativePayApply.availability(@pay_period.reload)
          }, status: result.replayed ? :ok : :created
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

        def require_phone_clock!
          company = @pay_period.company
          return if Timekeeping::NativePayApply.company_eligible?(company) &&
            ModuleSwitch.on?(company, Timekeeping::NativePayApply::SWITCH_KEY)

          render_module_switched_off
        end

        def refuse_impersonation
          return unless impersonated_session?

          render_view_as_forbidden
        end

        def authorize_preview_actor!
          company = @pay_period.company
          ActiveRecord::Base.transaction do
            Timekeeping::NativeDayProjection.authorize_preview_actor!(
              organization: company.organization,
              company: company,
              actor: current_user,
              request_method: request.request_method,
              action_name: action_name
            )
          end
        end

        def render_view_as_forbidden(_error = nil)
          render json: { code: "review_unauthorized", error: "Exit Sign in as before applying Payroll time." }, status: :forbidden
        end

        def render_module_switched_off(_error = nil)
          render json: { code: "module_switched_off", error: "Payroll time isn't available for this company." }, status: :not_found
        end

        def render_apply_error(error)
          render json: { code: error.code, error: error.message, details: error.details }, status: error.status
        end
      end
    end
  end
end
