# frozen_string_literal: true

module Api
  module V1
    module Client
      class TeamAccessController < BaseController
        before_action :no_store
        before_action :require_client_manager!
        before_action :require_firm_ops_enabled!

        rescue_from ModuleSwitch::Off do |error|
          render json: { error: error.message, code: "module_switch_off" }, status: :forbidden
        end

        rescue_from ModuleSwitch::OrganizationChanged do
          render json: { error: "Company organization changed. Reload and try again." }, status: :conflict
        end

        rescue_from ClientTeamAccess::ChangeRequestService::ValidationError do |error|
          render json: { error: error.message, details: error.details }, status: :unprocessable_content
        end

        rescue_from ClientTeamAccess::ChangeRequestService::IdempotencyConflict do |error|
          render json: { error: error.message }, status: :conflict
        end

        rescue_from ActiveRecord::RecordInvalid do |error|
          render json: { error: "Validation failed", details: error.record.errors.messages }, status: :unprocessable_content
        end

        def show
          render json: ClientTeamAccess::DirectoryQuery.new(
            company: current_company,
            current_user: current_user
          ).call
        end

        def create_change_request
          skip_default_audit_log!

          if Current.view_as_grant
            return render json: { error: "Support view is read-only. Ask the client manager to submit this request." },
              status: :forbidden
          end

          result = ClientTeamAccess::ChangeRequestService.new(
            company: current_company,
            actor: current_user,
            params: change_request_params,
            expected_organization_id: authorized_company_organization_id,
            request_context: {
              ip_address: request.remote_ip,
              user_agent: request.user_agent
            }
          ).call!

          serializer = ClientPortalThreadSerializer.new(current_user: current_user)
          render json: {
            thread_id: result.thread.id,
            message_id: result.message.id,
            thread: serializer.thread(result.thread, include_messages: true),
            message: serializer.message(result.message),
            request: result.request
          }, status: result.replayed ? :ok : :created
        end

        private

        def no_store
          response.headers["Cache-Control"] = "private, no-store"
        end

        def require_client_manager!
          return if current_user&.client? &&
            current_user.client_access_level == "manager" &&
            !current_user.client_viewer?

          render json: {
            error: "Only client managers can view or request team access changes.",
            code: "client_manager_required"
          }, status: :forbidden
        end

        def require_firm_ops_enabled!
          return if current_company.present? &&
            !current_company.practice_copy? &&
            current_user.practice_company_id.nil? &&
            ModuleSwitch.on?(current_company, ModuleSwitch::FIRM_OPS_KEY)

          raise ModuleSwitch::Off, "Team access is not enabled for this company."
        end

        def change_request_params
          raw = params[:change_request].is_a?(ActionController::Parameters) ? params[:change_request] : params
          raw.permit(:request_type, :target_user_id, :target_name, :target_email, :requested_role, :notes, :idempotency_key)
        end
      end
    end
  end
end
