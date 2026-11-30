# frozen_string_literal: true

module Api
  module V1
    module Admin
      class OverridesReportController < BaseController
        include RecentVerification

        before_action :require_direct_staff_session!
        rescue_from ArgumentError do |error|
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
          send_data build_report.csv, filename: "overrides.csv", type: "text/csv; charset=utf-8"
        end

        private

        def require_direct_staff_session!
          return unless impersonated_session?

          render json: { error: "Exit Sign in as to open the Overrides report." }, status: :forbidden
        end

        def rls_system_reason
          "Read-only Overrides report across clients accessible to the signed-in staff member"
        end

        def build_report
          companies = Company.where(id: current_user.accessible_company_ids).order(:name, :id).select do |company|
            TestWorkspaceAccessPolicy.allowed?(user: current_user, company: company, request_method: "GET",
              capability: :payroll_operations, controller_path: controller_path, action_name: action_name)
          end
          filters = params.permit(:company_id, :type, :status, :from, :through).to_h.symbolize_keys
          OverridesReport.new(companies: companies, filters: filters)
        end
      end
    end
  end
end
