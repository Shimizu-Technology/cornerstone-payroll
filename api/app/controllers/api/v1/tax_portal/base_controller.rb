# frozen_string_literal: true

module Api
  module V1
    module TaxPortal
      # Base controller for all Tax Client Portal endpoints (#983).
      #
      # Inherits ActionController::API directly WITHOUT CompanyRlsScoped,
      # Payroll Auditable, or ClerkAuthenticatable so Tax Client Portal sessions
      # remain completely independent of Payroll home-org company scopes,
      # PayrollInvitation.bind_from_metadata, and User#payroll_access_allowed?.
      #
      # Security gate order (design-phase-3.md §1.5):
      # 1. Fail-closed RlsDatabase.verify_isolated_runtime! (503) +
      #    Cache-Control: private, no-store on every response.
      # 2. Bearer JWT extraction + ClerkTokenVerifier#verify (dynamically
      #    accepting TaxPortalOriginRegistry origins).
      # 3. Reject employee-portal subdomain azp tokens.
      # 4. Reject blank or pending_ sub claims.
      # 5. Unconditional View-As and Clerk impersonation (act) refusal (403).
      # 6. StagingOutboundPolicy.staging? binding check + StagingOutboundPolicy.tester?.
      # 7. WriteMaintenance.enabled? refusal on unbound sign-ins and mutating
      #    portal endpoints.
      # 8. Never calls PayrollInvitation.bind_from_metadata.
      # 9. Unconditional MfaPolicy verification (surface: :tax_portal, independent
      #    of REQUIRE_MFA), active user check (skipping payroll_access_allowed?),
      #    SharedIdentity::SessionFence, and W4AssistedSigning facilitator fence.
      # 10. Resolve active TaxClientAccountLink (via tax_portal_links_for_user)
      #     and re-verify link.organization.active? and org.tax_practice.client_portal
      #     via organization_module_runtime_state, returning uniform 404 when
      #     unlinked, revoked, or switched off.
      # 11. Enter TenantScope.with_tax_portal(link.organization_id,
      #     link.tax_client_id, link_id: link.id) for profile-scoped actions.
      class BaseController < ActionController::API
        include MfaEnforceable
        include TaxAuditable

        rescue_from TaxAuditLog::AppendFailed, with: :render_tax_audit_unavailable

        CACHE_CONTROL_HEADER = "private, no-store"
        LINK_ID_HEADER = "X-Tax-Portal-Link-Id"
        ISOLATION_UNAVAILABLE = {
          error: "Tax Client Portal is temporarily unavailable. Try again shortly.",
          code: "tax_isolation_unavailable"
        }.freeze

        prepend_before_action :require_tax_isolation!
        prepend_before_action :set_portal_cache_control
        around_action :reset_current_context, prepend: true
        before_action :authenticate_portal_user!, :enforce_mfa!
        before_action :verify_portal_user_session!
        before_action :resolve_portal_link!, if: :require_portal_link_scope?
        around_action :with_tax_portal_scope, if: :require_portal_link_scope?

        private

        attr_reader :current_user, :current_portal_link, :portal_links, :portal_organization,
          :portal_origin_organization_id, :clerk_user_id

        def set_portal_cache_control
          response.headers["Cache-Control"] = CACHE_CONTROL_HEADER
        end

        def reset_current_context
          yield
        ensure
          Current.finish_action
        end

        def require_tax_isolation!
          RlsDatabase.verify_isolated_runtime!(ActiveRecord::Base.connection)
        rescue RlsDatabase::IsolatedRuntimeNotReadyError, ActiveRecord::ActiveRecordError => error
          PayrollTelemetry.log(:error, "tax_portal_isolation_unavailable", error_class: error.class.name,
            controller: controller_path, request_id: request.request_id)
          response.headers["Cache-Control"] = CACHE_CONTROL_HEADER
          render json: ISOLATION_UNAVAILABLE, status: :service_unavailable
        end

        def authenticate_portal_user!
          token = extract_bearer_token
          unless token
            return render json: { error: "Authorization header missing" }, status: :unauthorized
          end

          @clerk_token_payload = clerk_token_verifier.verify(token)
          unless @clerk_token_payload
            return render json: { error: "Invalid or expired token" }, status: :unauthorized
          end

          azp = @clerk_token_payload["azp"]
          if TenantSubdomainRegistry.client_origin?(azp)
            return render_tax_denied(
              :forbidden,
              reason: "Employee portal origin tokens are refused on Tax Client Portal routes",
              code: "employee_portal_origin_forbidden",
              actor_type: "anonymous",
              actor_user_id: nil
            )
          end

          if TaxPortalOriginRegistry.portal_origin?(azp)
            @portal_origin_organization_id = TaxPortalOriginRegistry.enabled_origin_organization_id(azp)
            @tax_audit_organization_id = @portal_origin_organization_id
            unless @portal_origin_organization_id
              return render_tax_denied(
                :not_found,
                reason: "Tax Client Portal origin is disabled or unconfigured",
                actor_type: "anonymous",
                actor_user_id: nil
              )
            end
          elsif require_portal_origin_when_configured? && TaxPortalOriginRegistry.configured?
            return render_tax_denied(
              :forbidden,
              reason: "Portal invite redemption requires a branded Tax Client Portal origin token",
              code: "tax_portal_origin_required",
              actor_type: "anonymous",
              actor_user_id: nil
            )
          end

          subject = @clerk_token_payload["sub"]
          unless subject.is_a?(String) && subject.present? && !subject.start_with?("pending_")
            return render json: { error: "Invalid Clerk identity" }, status: :unauthorized
          end

          @clerk_user_id = subject
          @current_user = User.find_by(clerk_id: subject)
          @tax_audit_organization_id ||= @current_user&.organization_id

          if view_as_or_impersonated?
            return render_tax_denied(
              :forbidden,
              reason: "View-As and impersonated sessions are never allowed on Tax Client Portal",
              code: "tax_view_as_prohibited"
            )
          end

          if StagingOutboundPolicy.staging? && !StagingOutboundPolicy.bindings.value?(subject)
            return render_tax_denied(
              :forbidden,
              reason: "Staging access is restricted to named testers",
              code: "staging_access_restricted"
            )
          end

          if StagingOutboundPolicy.staging? && !@current_user
            return render_tax_denied(
              :forbidden,
              reason: "Staging tester has not been explicitly bound",
              code: "staging_tester_unbound"
            )
          end

          if !@current_user && WriteMaintenance.enabled?
            return render_write_maintenance(
              "New Tax Client Portal sign-ins are paused during maintenance. Try again shortly using this same sign-in."
            )
          end

          if WriteMaintenance.enabled? && !(request.get? || request.head?)
            return render_write_maintenance(
              "Tax Client Portal writes are paused during maintenance. Try again shortly."
            )
          end

          if @current_user.nil? && !allow_unbound_clerk_user?
            return render_tax_denied(
              :unauthorized,
              reason: "Clerk account is not linked to Tax Client Portal",
              code: "tax_portal_account_unbound",
              actor_type: "anonymous",
              actor_user_id: nil
            )
          end

          if @current_user && !StagingOutboundPolicy.tester?(user_id: @current_user.id, email: @current_user.email, id: subject)
            denied_user = @current_user
            @current_user = nil
            render_tax_denied(
              :forbidden,
              reason: "Staging tester binding does not match",
              code: "staging_tester_mismatch",
              actor_type: "tax_client",
              actor_user_id: denied_user.id
            )
          end
        end

        # Mandatory MFA on all Tax Client Portal sessions independent of REQUIRE_MFA,
        # enforced via shared MfaEnforceable BEFORE invite binding or user checks.
        def mfa_policy_surface
          :tax_portal
        end

        def mfa_verification_required_for?(user)
          MfaPolicy.required_for?(user: user || @clerk_user_id, surface: mfa_policy_surface) &&
            !MfaPolicy.verified_second_factor?(@clerk_token_payload)
        end

        def deny_mfa!(user)
          render_portal_mfa_required!(user)
        end

        def verify_portal_user_session!
          if @current_user && !@current_user.active?
            inactive_user = @current_user
            @current_user = nil
            return render_tax_denied(
              :unauthorized,
              reason: "Account inactive",
              code: "account_inactive",
              actor_type: "tax_client",
              actor_user_id: inactive_user.id
            )
          end

          if @current_user && SharedIdentity::SessionFence.fenced?(@current_user, @clerk_token_payload)
            fenced_user = @current_user
            @current_user = nil
            return render_portal_session_fenced!(fenced_user)
          end

          if @current_user && W4AssistedSigning.facilitator_session_fenced?(user: @current_user, claims: @clerk_token_payload)
            fenced_user = @current_user
            @current_user = nil
            return render_portal_facilitator_fenced!(fenced_user)
          end

          set_portal_request_context
        end

        def set_portal_request_context
          if @current_user
            Current.user = @current_user
            Current.actor = AuditActor.for_user(@current_user)
          end
          Current.request_id = request.request_id
          Current.ip_address = request.remote_ip
          Current.user_agent = request.user_agent
        end

        def resolve_portal_link!
          all_links = TaxClientAccountLink.active_links_for_user(current_user.id)
          @portal_links = if portal_origin_organization_id
            all_links.select { |link| link.organization_id == portal_origin_organization_id }
          else
            all_links
          end

          requested_id = requested_portal_link_id
          @current_portal_link = if requested_id
            parsed_id = portal_record_id(requested_id)
            parsed_id && @portal_links.find { |link| link.id == parsed_id }
          else
            @portal_links.first
          end

          unless @current_portal_link
            return render_tax_denied(
              :not_found,
              reason: requested_id ? "Requested Tax Client Portal link not found or inactive" : "No active Tax Client Portal link for this user"
            )
          end

          @portal_organization = Organization.find_by(id: @current_portal_link.organization_id)
          unless @portal_organization&.active? && client_portal_switch_active?(@portal_organization.id)
            return render_tax_denied(
              :not_found,
              organization_id: @current_portal_link.organization_id,
              tax_client_id: @current_portal_link.tax_client_id,
              reason: "Organization inactive or org.tax_practice.client_portal is off"
            )
          end

          @tax_audit_organization_id = @current_portal_link.organization_id
          @tax_audit_tax_client_id = @current_portal_link.tax_client_id
        end

        def with_tax_portal_scope(&)
          TenantScope.with_tax_portal(
            current_portal_link.organization_id,
            current_portal_link.tax_client_id,
            link_id: current_portal_link.id,
            &
          )
        end

        def client_portal_switch_active?(organization_id)
          sql = ActiveRecord::Base.sanitize_sql_array([
            "SELECT ? = ANY (active_switch_keys) FROM organization_module_runtime_state(?)",
            OrganizationModuleSwitch::TAX_PRACTICE_CLIENT_PORTAL_KEY,
            Integer(organization_id)
          ])
          ActiveRecord::Base.uncached { ActiveRecord::Base.connection.select_value(sql) } == true
        end

        def render_portal_mfa_required!(user)
          raw_body = MfaPolicy.denial_body(@clerk_token_payload)
          portal_error = if raw_body[:code] == MfaPolicy::ENROLLMENT_REQUIRED_CODE
            "Set up two-step sign-in before accessing Tax Client Portal."
          else
            "Multi-factor authentication is required before accessing Tax Client Portal."
          end
          body = raw_body.merge(error: portal_error)
          record_tax_audit!(
            "security",
            action: "authentication#mfa_required_denied",
            outcome: "denied",
            http_status: 403,
            reason: "Tax Client Portal requires a verified second factor",
            actor_type: (user ? "tax_client" : "anonymous"),
            actor_user_id: user&.id,
            resource_type: (user ? "User" : nil),
            resource_id: user&.id&.to_s,
            metadata: { source: "tax_portal", code: body.fetch(:code) }
          )
          response.headers["Cache-Control"] = CACHE_CONTROL_HEADER
          render json: body, status: :forbidden
        end

        def render_portal_session_fenced!(user)
          body = SharedIdentity::SessionFence::SIGN_IN_AGAIN
          record_tax_audit!(
            "security",
            action: "authentication#session_fenced",
            outcome: "denied",
            http_status: 401,
            reason: "Session predates the login's reactivation",
            actor_type: "tax_client",
            actor_user_id: user.id,
            resource_type: "User",
            resource_id: user.id.to_s,
            metadata: { code: body.fetch(:code) }
          )
          response.headers["Cache-Control"] = CACHE_CONTROL_HEADER
          render json: body, status: :unauthorized
        end

        def render_portal_facilitator_fenced!(user)
          record_tax_audit!(
            "security",
            action: "authentication#facilitator_session_fenced",
            outcome: "denied",
            http_status: 401,
            reason: "Session ended for an assisted W-4 handoff",
            actor_type: "tax_client",
            actor_user_id: user.id,
            resource_type: "User",
            resource_id: user.id.to_s,
            metadata: { code: "session_revoked" }
          )
          response.headers["Cache-Control"] = CACHE_CONTROL_HEADER
          render json: { error: "Your session ended for an assisted W-4 handoff. Sign in again.", code: "session_revoked" },
            status: :unauthorized
        end

        def render_tax_denied(status = :forbidden, **)
          super
          response.headers["Cache-Control"] = CACHE_CONTROL_HEADER
        end

        def render_tax_audit_unavailable
          super
          response.headers["Cache-Control"] = CACHE_CONTROL_HEADER
        end

        def render_write_maintenance(message = nil)
          response.headers["Retry-After"] = WriteMaintenance::RETRY_AFTER.to_s
          response.headers["Cache-Control"] = CACHE_CONTROL_HEADER
          render json: WriteMaintenance.payload(message), status: :service_unavailable
        end

        def allow_unbound_clerk_user?
          false
        end

        def require_portal_link_scope?
          true
        end

        def require_portal_origin_when_configured?
          false
        end

        def requested_portal_link_id
          request.headers[LINK_ID_HEADER].presence || params[:link_id].presence
        end

        def portal_record_id(value)
          id = value.to_s
          id.to_i if id.match?(TenantScope::POSITIVE_ID) && id.to_i <= 2**63 - 1
        end

        def view_as_requested?
          request.headers[ViewAsGrant::HEADER] != nil
        end

        def view_as_or_impersonated?
          view_as_requested? || @clerk_token_payload&.key?("act") == true
        end

        def extract_bearer_token
          header = request.headers["Authorization"]
          return nil unless header&.start_with?("Bearer ")

          header.split(" ").last
        end

        def clerk_token_verifier
          @clerk_token_verifier ||= ClerkTokenVerifier.new
        end

        def tax_audit_actor_type
          tax_audit_user ? "tax_client" : "anonymous"
        end
      end
    end
  end
end
