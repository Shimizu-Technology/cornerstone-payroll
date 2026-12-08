# frozen_string_literal: true

module Api
  module V1
    module Admin
      # Deliberately independent of the current company header, including a
      # stale/expired selected company. Each row is scoped again by the query.
      class ClientInboxController < ApplicationController
        include CompanyRlsScoped
        include Auditable
        before_action :require_inbox_access!

        def index
          render json: query.page
        rescue ArgumentError => error
          render json: { error: error.message }, status: :unprocessable_entity
        end

        def counts
          render json: { data: query.summary }
        rescue ArgumentError => error
          render json: { error: error.message }, status: :unprocessable_entity
        end

        def hr_tasks
          unless StaffRolePolicy.allowed?(current_user, :payroll_operations)
            return render(json: { error: StaffRolePolicy.error_message(:payroll_operations) }, status: :forbidden)
          end

          response.headers["Cache-Control"] = "private, no-store"
          render json: FirmHrTaskQueueQuery.new(
            user: current_user,
            params: params.permit(:company_id, :owner_party, :due, :cursor, :per_page)
          ).page
        rescue ArgumentError => error
          render json: { error: error.message }, status: :unprocessable_entity
        end

        # C-03 Payroll Run Board. Answers enabled: false (no rows, zero counts)
        # when none of the user's accessible companies has payroll.firm_ops on.
        def run_board
          return head :not_found if Current.view_as_grant
          unless StaffRolePolicy.allowed?(current_user, :payroll_operations)
            return render(json: { error: StaffRolePolicy.error_message(:payroll_operations) }, status: :forbidden)
          end

          response.headers["Cache-Control"] = "private, no-store"
          payload = nil
          ApplicationRecord.with_connection do |connection|
            connection.transaction(requires_new: true) do
              connection.execute("SET LOCAL statement_timeout = '5s'")
              payload = FirmPayrollRunBoardQuery.new(user: current_user).call
              raise ActiveRecord::Rollback
            end
          end
          render json: payload
        rescue ActiveRecord::QueryCanceled, FirmPayrollRunBoardQuery::TimeBudgetExceeded
          render json: { error: "The payroll run board took too long to load. Try again." }, status: :service_unavailable
        end

        private

        def rls_system_reason
          "Client inbox spans authorized companies"
        end

        def query
          ClientInboxQuery.new(user: current_user, params: params.permit(:company_id, :kind, :status, :owner_party, :cursor, :per_page))
        end

        def require_inbox_access!
          return render(json: { error: "Staff access required" }, status: :forbidden) unless current_user&.payroll_access_allowed? && StaffRolePolicy.allowed?(current_user, :staff_workspace)

          organization_id = request.headers["X-Organization-Id"]
          if organization_id.present? && organization_id != current_user.organization_id.to_s
            render json: { error: "You do not have access to this organization" }, status: :forbidden
          end
        end
      end
    end
  end
end
