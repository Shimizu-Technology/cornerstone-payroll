# frozen_string_literal: true

module Api
  module V1
    module Admin
      # Accounting re-keying measurement log and firm summary (M4.5 p3.05,
      # #873). Reading needs payroll operations; logging and removing a
      # session need filing review and payroll.register_import on for that
      # client. Sessions stay readable after the switch is turned off.
      class AccountingHandoffMeasurementsController < ApplicationController
        include CompanyRlsScoped
        include Auditable

        CREATE_KEYS = %i[company_id pay_period_id target_system minutes_spent error_count error_notes].freeze
        FILTER_KEYS = %i[company_id target_system include_demo active_company_id].freeze

        rescue_from AccountingHandoffMeasurements::SummaryQuery::UnauthorizedError do
          render json: { error: "Staff access required" }, status: :forbidden
        end

        rescue_from AccountingHandoffMeasurements::Recorder::AccessChanged, ModuleSwitch::OrganizationChanged do
          render json: {
            error: "This client workspace is unavailable or your access has changed. Nothing was saved.",
            code: "company_context_unavailable"
          }, status: :forbidden
        end

        rescue_from AccountingHandoffMeasurements::Recorder::SwitchOff do |error|
          render json: { error: error.message, code: "register_import_off" }, status: :unprocessable_entity
        end

        rescue_from AccountingHandoffMeasurements::Recorder::NotFound, AccountingHandoffMeasurements::SummaryQuery::NotFound do |error|
          render json: { error: error.message }, status: :not_found
        end

        rescue_from ArgumentError do |error|
          render json: { error: error.message }, status: :unprocessable_entity
        end

        rescue_from ActiveRecord::RecordInvalid do |error|
          render json: {
            error: error.record.errors.full_messages.join(", "),
            details: error.record.errors.messages
          }, status: :unprocessable_entity
        end

        before_action :require_staff_access!

        def index
          render json: summary_query(filter_params).call
        end

        def availability
          render json: { available: summary_query.available? }
        end

        def create
          company = resolve_accessible_company!(create_params[:company_id])
          return if performed?

          measurement = recorder.create!(company: company, attributes: create_params.except(:company_id))
          skip_default_audit_log!
          render json: { data: { id: measurement.id, company_id: measurement.company_id } }, status: :created
        end

        def destroy
          measurement_id = AccountingHandoffMeasurements::Recorder.parse_id(params[:id])
          measurement = AccountingHandoffMeasurement
            .where(company_id: accessible_companies_relation.select(:id))
            .find_by(id: measurement_id) if measurement_id
          return render json: { error: "Logged session not found" }, status: :not_found unless measurement

          recorder.destroy!(company: measurement.company, measurement_id: measurement.id)
          skip_default_audit_log!
          head :no_content
        end

        private

        def rls_system_reason
          "Accounting re-keying measurements span authorized staff companies"
        end

        def require_staff_access!
          response.headers["Cache-Control"] = "private, no-store"

          if Current.view_as_grant
            return render json: { error: "Staff access required" }, status: :forbidden
          end

          unless current_user && StaffRolePolicy.allowed?(current_user, :staff_workspace)
            return render json: { error: "Staff access required" }, status: :forbidden
          end

          required_capability = StaffRolePolicy.capability_for(controller_path: controller_path, action_name: action_name) || :payroll_operations
          unless current_user.payroll_access_allowed? && StaffRolePolicy.allowed?(current_user, required_capability)
            return render json: { error: StaffRolePolicy.error_message(required_capability) }, status: :forbidden
          end

          raw_org_id = request.headers["X-Organization-Id"].presence
          if raw_org_id && raw_org_id != current_user.organization_id.to_s
            render json: { error: "You do not have access to this organization" }, status: :forbidden
          end
        end

        def summary_query(query_params = {})
          AccountingHandoffMeasurements::SummaryQuery.new(
            user: current_user,
            params: query_params,
            default_company_id: request.headers["X-Company-Id"].presence
          )
        end

        def recorder
          AccountingHandoffMeasurements::Recorder.new(
            actor: current_user,
            expected_organization_id: current_user.organization_id,
            ip_address: request.remote_ip,
            user_agent: request.user_agent
          )
        end

        def accessible_companies_relation
          AccountingHandoffMeasurements::SummaryQuery.accessible_companies_relation(current_user)
        end

        def resolve_accessible_company!(raw_company_id)
          company_id = AccountingHandoffMeasurements::Recorder.parse_id(raw_company_id)
          unless company_id
            render json: { error: "Select a valid client" }, status: :unprocessable_entity
            return nil
          end

          company = accessible_companies_relation.find_by(id: company_id)
          unless company && company.organization_id == current_user.organization_id
            render json: { error: "Company not found" }, status: :not_found
            return nil
          end

          company
        end

        def filter_params
          scalar_params(params, FILTER_KEYS)
        end

        def create_params
          @create_params ||= begin
            source = params[:measurement].is_a?(ActionController::Parameters) ? params.require(:measurement) : params
            scalar_params(source, CREATE_KEYS)
          end
        end

        # ActionController::Parameters#permit silently drops arrays and objects
        # for scalar keys. Refuse them so a malformed payload never logs a
        # session without its pay period or widens a filter to every client.
        def scalar_params(source, keys)
          permitted = source.permit(*keys)
          rejected = keys.find { |key| source.key?(key) && !permitted.key?(key) }
          raise ArgumentError, "#{rejected.to_s.humanize} must be a single value" if rejected

          permitted
        end
      end
    end
  end
end
