# frozen_string_literal: true

module Api
  module V1
    module EmployeePortal
      # GET /api/v1/employee/workspaces: the other destinations this login may
      # open from the employee app (p2.01), before or without a link session.
      # Only a flag, URLs and grant names: the employee app, staff console and
      # time entry check their own permissions on every request.
      class WorkspacesController < BaseController
        include RecentVerification

        skip_before_action :require_employee_link!

        def show
          return head :not_found if Current.view_as_grant || impersonated_session?

          grants = Timekeeping::TimeOnly.openable_grants(@current_user, azp: azp, origin: request_origin)
          render json: {
            employee_app: EmployeeLinks.openable_links(@current_user, azp: azp, origin: request_origin).any?,
            staff_console_url: WorkspaceDestinations.staff_console_url(@current_user),
            time_only_grants: grants.map { |grant| Timekeeping::TimeOnly.serialize_grant_for_contributor(grant) }
          }
        end

        private

        def rls_system_reason
          "Resolve workspace destinations for verified Clerk user"
        end

        def current_company_id
          nil
        end

        def azp
          @clerk_token_payload&.fetch("azp", nil)
        end
      end
    end
  end
end
