# frozen_string_literal: true

module Api
  module V1
    module AssistedW4
      class SessionsController < ActionController::API
        FORBIDDEN_IDENTIFIER_KEYS = %w[session_id employee_id company_id].freeze

        before_action :set_private_no_store_headers!
        before_action :reject_manager_authorization_header!
        before_action :reject_client_supplied_identifiers!
        before_action :require_verified_proxy!, only: :redeem
        around_action :with_grant_scope!, only: %i[redeem abort]
        around_action :with_session_scope!, only: %i[ack step sign cancel]

        rescue_from ModuleSwitch::Off do |error|
          render json: { error: error.message, code: "module_switched_off" }, status: :not_found
        end

        rescue_from W4EmployeeEntries::Error do |error|
          render json: { error: error.message, code: error.code }, status: error.status
        end

        rescue_from W4SsnFingerprint::KeyUnavailable do
          render json: {
            error: "Social Security number verification is unavailable. Try again later.",
            code: "w4_fingerprint_unavailable"
          }, status: :service_unavailable
        end

        rescue_from OfficialPdfOverlay::TemplateUnavailableError, R2StorageService::UploadError,
          R2StorageService::DownloadError, R2StorageService::ConfigurationError do
          render json: {
            error: "The W-4 PDF is unavailable. Try again later.",
            code: "w4_copy_unavailable"
          }, status: :service_unavailable
        end

        def redeem
          result = W4AssistedSigning.redeem!(
            session_id: @assisted_session_id,
            company_id: @assisted_company_id
          )
          render json: { data: result }, status: :ok
        end

        def ack
          result = W4AssistedSigning.acknowledge!(
            session_id: @assisted_session_id,
            company_id: @assisted_company_id
          )
          render json: { data: result }, status: :ok
        end

        def abort
          input = request.request_parameters
          W4AssistedSigning.abort_grant!(
            session_id: @assisted_session_id,
            company_id: @assisted_company_id,
            reason: input["reason"].presence || "signout_failed"
          )
          head :no_content
        end

        def step
          input = request.request_parameters
          result = W4AssistedSigning.save_step!(
            session_id: @assisted_session_id,
            company_id: @assisted_company_id,
            step: input["step"].to_s,
            entries: input["w4_entries"],
            ssn: input["ssn"]
          )
          render json: { data: result }, status: :ok
        end

        def sign
          input = request.request_parameters
          result = W4AssistedSigning.sign!(
            session_id: @assisted_session_id,
            company_id: @assisted_company_id,
            entries: input["w4_entries"],
            payload_sha256: input["payload_sha256"],
            ceremony_id: input["ceremony_version_id"],
            ceremony_digest: input["ceremony_digest"],
            typed_name: input["typed_name"],
            ip_address: request.remote_ip,
            user_agent: request.user_agent
          )
          render json: { data: result }, status: :created
        end

        def cancel
          W4AssistedSigning.cancel!(
            session_id: @assisted_session_id,
            company_id: @assisted_company_id
          )
          head :no_content
        end

        private

        def require_verified_proxy!
          AssistedW4ProxyIp.require_verified_ip!(request)
        end

        def set_private_no_store_headers!
          response.headers["Cache-Control"] = "private, no-store"
          response.headers["Pragma"] = "no-cache"
          response.headers["X-Content-Type-Options"] = "nosniff"
        end

        def reject_manager_authorization_header!
          return if request.headers["Authorization"].blank?

          render json: {
            code: "w4_assisted_manager_auth_present",
            error: "Sign out of Payroll before continuing assisted W-4 signing."
          }, status: :forbidden
        end

        def reject_client_supplied_identifiers!
          if contains_forbidden_identifier?(request.query_parameters) ||
              contains_forbidden_identifier?(request.request_parameters)
            render json: {
              code: "w4_assisted_forbidden_params",
              error: "Session, employee, and company identifiers are managed by the server."
            }, status: :bad_request
          end
        end

        def contains_forbidden_identifier?(object)
          case object
          when Hash
            object.any? do |key, value|
              FORBIDDEN_IDENTIFIER_KEYS.include?(key.to_s) || contains_forbidden_identifier?(value)
            end
          when Array
            object.any? { |item| contains_forbidden_identifier?(item) }
          else
            false
          end
        end

        def with_grant_scope!
          digest = EmployeeW4AssistedSession.digest_token(request.headers["X-Assisted-W4-Grant"].to_s)
          return render_invalid_grant if digest.blank?

          if action_name == "redeem"
            return render_invalid_grant unless AssistedW4Handoff.cookie_matches?(request, digest)
          end

          AssistedW4Handoff.clear_cookie(response, digest)
          ref, ended = TenantScope.as_system(reason: "Resolve assisted W-4 launch grant") do
            open_ref = EmployeeW4AssistedSession.open_sessions.where(launch_grant_digest: digest).pick(:id, :company_id)
            if open_ref
              [ open_ref, false ]
            else
              [ nil, EmployeeW4AssistedSession.where(launch_grant_digest: digest).exists? ]
            end
          end
          if ref.nil?
            return head(:no_content) if ended && action_name == "abort"
            return render_ended_grant if ended

            return render_invalid_grant
          end

          @assisted_session_id, @assisted_company_id = ref
          TenantScope.with_company(@assisted_company_id) { yield }
        end

        def render_invalid_grant
          render json: { code: "w4_assisted_grant_invalid", error: "This assisted W-4 handoff link is invalid." }, status: :unauthorized
        end

        def render_ended_grant
          render json: { code: "w4_assisted_grant_invalid", error: "This assisted W-4 handoff link is no longer valid." }, status: :gone
        end

        def with_session_scope!
          digest = EmployeeW4AssistedSession.digest_token(request.headers["X-Assisted-W4-Session"].to_s)
          if digest.blank?
            return render json: { code: "w4_assisted_session_invalid", error: "This assisted W-4 session has ended." }, status: :unauthorized
          end

          ref, ended = TenantScope.as_system(reason: "Resolve assisted W-4 session credential") do
            active_ref = EmployeeW4AssistedSession.where(status: "active", session_token_digest: digest).pick(:id, :company_id)
            if active_ref
              [ active_ref, false ]
            else
              [ nil, EmployeeW4AssistedSession.where(session_token_digest: digest).exists? ]
            end
          end
          if ref.nil?
            return head(:no_content) if ended && action_name == "cancel"
            return render_ended_session if ended

            return render json: { code: "w4_assisted_session_invalid", error: "This assisted W-4 session has ended." }, status: :unauthorized
          end

          @assisted_session_id, @assisted_company_id = ref
          TenantScope.with_company(@assisted_company_id) { yield }
        end

        def render_ended_session
          render json: { code: "w4_assisted_session_invalid", error: "This assisted W-4 session has ended." }, status: :gone
        end
      end
    end
  end
end
