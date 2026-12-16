# frozen_string_literal: true

module Api
  module V1
    module Admin
      class TimekeepingNativeHoursPreviewsController < BaseController
        rescue_from ModuleSwitch::Off, with: :render_module_switched_off
        rescue_from Timekeeping::ShiftReview::Error, with: :render_timekeeping_error
        rescue_from Timekeeping::PhoneClock::Error, with: :render_timekeeping_error

        prepend_before_action :set_private_no_store_headers
        before_action :require_module_enabled!

        def show
          return render_view_as_forbidden if Current.view_as_grant.present?

          render json: service.preview(
            company: current_company,
            actor: current_user,
            pay_period_id: params[:pay_period_id],
            employee_id: params[:employee_id],
            persist: false,
            request_method: "GET",
            action_name: "show"
          )
        end

        def create
          return render_view_as_forbidden if Current.view_as_grant.present?

          render json: service.preview(
            company: current_company,
            actor: current_user,
            pay_period_id: params[:pay_period_id],
            employee_id: params[:employee_id],
            persist: true,
            request_method: "POST",
            action_name: "create"
          )
        end

        private

        # Set before the dark-gate so a switched-off 404 is never cacheable either.
        def set_private_no_store_headers
          response.headers["Cache-Control"] = "private, no-store"
        end

        def service
          @service ||= Timekeeping::NativeHoursWorksheetPreview.new
        end

        def require_module_enabled!
          return if current_company&.active? && current_company.operating? && !current_company.practice_copy? &&
            ModuleSwitch.on?(current_company, Timekeeping::NativeHoursWorksheetPreview::SWITCH_KEY)

          render_module_switched_off
        end

        def render_view_as_forbidden
          render json: {
            code: "review_unauthorized",
            error: "Support view sessions cannot preview or project native timekeeping hours."
          }, status: :forbidden
        end

        def render_module_switched_off
          render json: { code: "module_switched_off", error: "Phone clock is switched off for this company." }, status: :not_found
        end

        def render_timekeeping_error(error)
          render json: { code: error.code, error: error.message }.merge(error.details), status: error.status
        end
      end
    end
  end
end
