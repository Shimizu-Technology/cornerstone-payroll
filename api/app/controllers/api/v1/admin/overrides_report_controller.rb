# frozen_string_literal: true

module Api
  module V1
    module Admin
      class OverridesReportController < BaseController
        include RecentVerification

        before_action :require_direct_staff_session!
        rescue_from OverridesReport::FilterError do |error|
          render json: { error: error.message }, status: :unprocessable_entity
        end

        def index
          report = build_report
          render json: report.page(params[:page]).merge(
            clients: report.companies.values.map { |company| { id: company.id, name: company.name } },
            types: OverridesReport::TYPES, statuses: OverridesReport::STATUSES
          )
        end

        def export
          report = build_report
          data, count = report.csv
          AuditLog.record!(user: current_user, company_id: nil, action: "overrides_report#export", record_type: "overrides_report",
            metadata: { filters: report.filters, row_count: count })
          send_data data, filename: "overrides.csv", type: "text/csv; charset=utf-8"
        end

        private

        def require_direct_staff_session!
          if impersonated_session?
            render json: { error: "Exit Sign in as to open the Overrides report." }, status: :forbidden
          elsif !StaffRolePolicy.allowed?(current_user, :manage_client_administration)
            render json: { error: "Manager or admin access required" }, status: :forbidden
          end
        end

        def rls_system_reason
          "Overrides report across accessible clients and organization-level export audit"
        end

        def build_report
          companies = Company.where(id: current_user.accessible_company_ids).order(:name, :id).select do |company|
            TestWorkspaceAccessPolicy.allowed?(user: current_user, company: company, request_method: "GET",
              capability: :payroll_operations, controller_path: controller_path, action_name: action_name)
          end
          filters = params.permit(:company_id, :type, :status, :from, :through, :include_test_workspaces).to_h.symbolize_keys
          OverridesReport.new(companies: companies, filters: filters,
            audit_access: StaffRolePolicy.allowed?(current_user, :view_audit_history))
        end
      end
    end
  end
end
