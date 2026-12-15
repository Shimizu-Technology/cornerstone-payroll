# frozen_string_literal: true

module Api
  module V1
    module EmployeePortal
      class ScheduleController < BaseController
        include RecentVerification

        before_action :require_schedule_access!

        rescue_from Timekeeping::Assignments::Error, with: :render_assignment_error
        rescue_from Timekeeping::Assignments::AuthorizationError, with: :render_unavailable
        rescue_from ModuleSwitch::Off, with: :module_switched_off

        def show
          response.headers["Cache-Control"] = "private, no-store"
          payload = service.worker_portal_payload(
            context: @employee_link,
            actor: current_user,
            link: @employee_link,
            impersonated: impersonated_session?,
            page: params[:page],
            per_page: params[:per_page]
          )
          render json: payload.merge(
            Timekeeping::ScheduleBoard.new.worker_shifts_payload(
              company: @employee_link.company,
              employee: @employee_link.employee,
              week_start: params[:week_start]
            )
          )
        end

        private

        def service
          @service ||= Timekeeping::Assignments.new
        end

        def require_schedule_access!
          return head :not_found if impersonated_session? || Current.view_as_grant.present? || @employee_link.nil?
          return module_switched_off unless ModuleSwitch.on?(@employee_link.company, Timekeeping::Assignments::SWITCH_KEY)
          return if Timekeeping::PhoneClock.can_view?(
            link: @employee_link,
            user: current_user,
            impersonated: impersonated_session?
          )

          head :not_found
        end

        def module_switched_off
          render json: { code: "module_switched_off" }, status: :not_found
        end

        def render_unavailable
          head :not_found
        end

        def render_assignment_error(error)
          render json: { code: error.code, error: error.message }.merge(error.details), status: error.status
        end
      end
    end
  end
end
