# frozen_string_literal: true

module Api
  module V1
    module EmployeePortal
      class ScheduleController < BaseController
        include RecentVerification

        before_action :require_schedule_access!
        before_action :require_active_selection_worker!, only: %i[create_selection]

        rescue_from Timekeeping::Assignments::Error, with: :render_assignment_error
        rescue_from Timekeeping::Assignments::AuthorizationError, with: :render_unavailable
        rescue_from Timekeeping::Assignments::SessionFencedError, with: :render_session_fenced
        rescue_from ModuleSwitch::Off, with: :module_switched_off

        def show
          response.headers["Cache-Control"] = "no-store"
          render json: service.worker_portal_payload(
            context: @employee_link,
            actor: current_user,
            link: @employee_link,
            impersonated: impersonated_session?
          )
        end

        def create_selection
          input = request.request_parameters
          result = service.record_selection!(
            context: @employee_link,
            actor: current_user,
            link: @employee_link,
            site_id: input["site_id"],
            work_category_id: input["work_category_id"],
            expected_assignment_version: input["expected_assignment_version"],
            note: input["note"],
            azp: @clerk_token_payload&.dig("azp"),
            origin: request_origin,
            impersonated: impersonated_session?,
            verified_session: verified_employee_session,
            verified_assisted_fence_generation: @verified_assisted_fence_generation
          )
          skip_default_audit_log!
          render json: result, status: :created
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

        def require_active_selection_worker!
          return if Timekeeping::PhoneClock.can_clock?(
            link: @employee_link,
            user: current_user,
            impersonated: impersonated_session?
          )

          head :not_found
        end

        def module_switched_off
          render json: { code: "module_switched_off" }, status: :not_found
        end

        def render_session_fenced
          render json: EmployeeLinks::SessionFence::SIGN_IN_AGAIN, status: :unauthorized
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
