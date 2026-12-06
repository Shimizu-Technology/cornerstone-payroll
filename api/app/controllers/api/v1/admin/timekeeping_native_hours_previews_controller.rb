# frozen_string_literal: true

module Api
  module V1
    module Admin
      class TimekeepingNativeHoursPreviewsController < BaseController
        rescue_from ModuleSwitch::Off, with: :render_module_switched_off
        rescue_from Timekeeping::ShiftReview::Error, with: :render_review_error
        rescue_from Timekeeping::PhoneClock::Error, with: :render_clock_error

        before_action :require_module_enabled!

        def show
          response.headers["Cache-Control"] = "private, no-store"
          render json: service.preview(
            company: current_company,
            actor: current_user,
            pay_period_id: params[:pay_period_id],
            employee_id: params[:employee_id]
          )
        end

        private

        def service
          @service ||= Timekeeping::NativeHoursWorksheetPreview.new
        end

        def require_module_enabled!
          return if ModuleSwitch.on?(current_company, Timekeeping::NativeHoursWorksheetPreview::SWITCH_KEY)

          render_module_switched_off
        end

        def render_module_switched_off
          render json: { code: "module_switched_off", error: "Phone clock is switched off for this company." }, status: :not_found
        end

        def render_review_error(error)
          render json: { code: error.code, error: error.message }.merge(error.details), status: error.status
        end

        def render_clock_error(error)
          render json: { code: error.code, error: error.message }.merge(error.details), status: error.status
        end
      end
    end
  end
end
