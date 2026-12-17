# frozen_string_literal: true

module Api
  module V1
    module Admin
      # Convert a stored external workforce snapshot into native time,
      # schedules and leave (p3.13, #886), compare source and target, and see
      # every record that did not convert. Firm admins only; a company without
      # the phone clock gets 404; View As and Sign in as sessions are refused.
      class ExternalWorkforceConversionsController < BaseController
        include RecentVerification

        # Every response, including 401/403/404, carries no-store.
        prepend_before_action { response.headers["Cache-Control"] = "private, no-store" }

        rescue_from ModuleSwitch::Off, with: :render_module_switched_off
        rescue_from ExternalWorkforceHistory::Error, with: :render_history_error
        rescue_from ActiveRecord::StaleObjectError, with: :render_stale_conversion

        before_action :require_module_enabled!
        before_action :forbid_impersonated_sessions!

        def index
          render json: workspace.index(company: current_company)
        end

        def show_run
          render json: workspace.run(company: current_company, run_id: params[:id])
        end

        def items
          render json: workspace.items(company: current_company, run_id: params[:id], disposition: params[:disposition],
            record_type: params[:record_type], query: params[:q], page: params[:page])
        end

        def role_mappings
          render json: { role_mappings: workspace.role_mappings(company: current_company, run_id: params[:id]) }
        end

        def leave_requests
          render json: workspace.leave_requests(company: current_company, run_id: params[:id], status: params[:status], leave_type: params[:leave_type])
        end

        def leave_trace
          render json: workspace.leave_trace(company: current_company, run_id: params[:id], source_id: params[:source_id])
        end

        def reconciliation
          render json: ExternalWorkforceHistory::Conversion::Reconciliation.new.report(company: current_company, snapshot_id: params[:snapshot_id])
        end

        # Starts or resumes the snapshot's conversion. Safe to repeat: records
        # that already converted are not touched. `limit` caps the records
        # attempted in this request; call again to continue.
        def convert
          skip_default_audit_log!
          input = request.request_parameters
          result = ExternalWorkforceHistory::Conversion::Runner.new.convert!(
            company: current_company, snapshot_id: params[:snapshot_id], limit: input["limit"], authorize: write_authorizer
          )
          AuditLog.record!(
            user: current_user, organization_id: current_company.organization_id, company_id: current_company.id,
            action: "external_workforce_history#conversion_attempted", record_type: "ExternalWorkforceConversionRun", record_id: result[:id],
            event_category: "configuration",
            metadata: { snapshot_id: result[:snapshot_id], status: result[:status], attempt_count: result[:attempt_count], processed: result[:processed] }
          )
          render json: result
        end

        private

        def workspace
          @workspace ||= ExternalWorkforceHistory::Conversion::Workspace.new
        end

        def write_authorizer
          ->(locked_company) { revalidate_current_company_write_access!(company: locked_company) }
        end

        def require_module_enabled!
          render_module_switched_off unless ExternalWorkforceHistory::Gate.enabled?(current_company)
        end

        # Support view sessions and Clerk "Sign in as" sessions never see or
        # change original pay evidence.
        def forbid_impersonated_sessions!
          return unless Current.view_as_grant || impersonated_session?

          render json: {
            code: Current.view_as_grant ? "view_as_forbidden" : "impersonation_forbidden",
            error: "Workforce history conversion is not available while viewing or signed in as another user."
          }, status: :forbidden
        end

        def render_module_switched_off
          render json: { code: "module_switched_off", error: "Phone clock is switched off for this company." }, status: :not_found
        end

        # Another request changed the run (or an item) while this one worked; nothing from this request is kept half-done.
        def render_stale_conversion(_error)
          render json: { code: "conversion_changed", error: "Another request changed this conversion while it was running. Reload and run it again." }, status: :conflict
        end

        def render_history_error(error)
          render json: { code: error.code, error: error.message }.merge(error.details), status: error.status
        end
      end
    end
  end
end
