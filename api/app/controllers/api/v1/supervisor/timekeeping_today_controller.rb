# frozen_string_literal: true

module Api
  module V1
    module Supervisor
      # Today attention and live Who's Working board for company-scoped time supervisors (p3.08, #881).
      class TimekeepingTodayController < BaseController
        rescue_from ModuleSwitch::Off, with: :render_module_switched_off
        rescue_from Timekeeping::TodayAttention::Error, with: :render_today_error

        before_action :require_today_available!

        def show
          render json: service.payload(
            company: current_company,
            actor: current_user,
            scope: Timekeeping::TodayAttention::SUPERVISOR_SCOPE
          )
        end

        def whos_working
          render json: service.whos_working_payload(
            company: current_company,
            actor: current_user,
            scope: Timekeeping::TodayAttention::SUPERVISOR_SCOPE
          )
        end

        private

        def service
          @service ||= Timekeeping::TodayAttention.new
        end

        def require_today_available!
          return if Timekeeping::TodayAttention.available?(current_company)

          render_module_switched_off
        end

        def render_module_switched_off
          render json: { code: "module_switched_off", error: "Today attention isn't available for this company." }, status: :not_found
        end

        def render_today_error(error)
          render json: { code: error.code, error: error.message }.merge(error.details), status: error.status
        end
      end
    end
  end
end
