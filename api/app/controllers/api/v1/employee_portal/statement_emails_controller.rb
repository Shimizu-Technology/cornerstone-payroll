# frozen_string_literal: true

module Api
  module V1
    module EmployeePortal
      # POST /api/v1/employee/statement_email (#880): emails one of the
      # worker's own pay stubs to their own verified address as a link. Never
      # in a support view or a Clerk "Sign in as" session; those get the usual
      # bare 404, as does every company where it isn't switched on.
      class StatementEmailsController < BaseController
        include RecentVerification

        before_action :require_statement_email!

        rescue_from Timekeeping::Kiosk::Error, with: :render_statement_error
        rescue_from Timekeeping::PhoneClock::SessionFencedError, with: :render_session_fenced
        rescue_from ModuleSwitch::Off, with: :module_switched_off

        def create
          skip_default_audit_log!
          statement_id = request.request_parameters["statement_id"]
          render json: service.send_own!(
            link: @employee_link,
            user: current_user,
            statement_id: statement_id.is_a?(String) ? statement_id : nil,
            verified_session: verified_employee_session,
            verified_assisted_fence_generation: @verified_assisted_fence_generation
          ), status: :created
        end

        private

        # The base controller's no-store runs before every other check, so
        # this one setter keeps the answer private to the worker's browser on
        # every response, errors included.
        def set_employee_portal_no_store
          response.headers["Cache-Control"] = "private, no-store"
        end

        def service
          @service ||= WorkerStatements::Delivery.new
        end

        def require_statement_email!
          return head :not_found if impersonated_session? || @employee_link.nil?

          module_switched_off unless WorkerStatements.available?(@employee_link.company)
        end

        def render_statement_error(error)
          return head :not_found if error.status == :not_found && error.code == "not_found"

          response.set_header("Retry-After", error.retry_after.to_s) if error.retry_after
          render json: { code: error.code, error: error.message }.merge(error.details), status: error.status
        end

        def render_session_fenced
          render json: EmployeeLinks::SessionFence::SIGN_IN_AGAIN, status: :unauthorized
        end

        def module_switched_off
          render json: { code: "module_switched_off" }, status: :not_found
        end
      end
    end
  end
end
