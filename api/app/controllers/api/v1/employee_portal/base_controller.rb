# frozen_string_literal: true

module Api
  module V1
    module EmployeePortal
      class BaseController < ActionController::API
        include MfaEnforceable
        include EmployeePortalRequestContext

        before_action :set_employee_portal_no_store
        before_action :authenticate_employee_user!, :enforce_mfa!
        include ViewAsEnforcement
        include SupportSessionRefusal
        include PracticePassSignIn
        before_action :require_live_runtime_protections!
        before_action :require_employee_link!
        before_action :require_guarded_demo_process!
        include CompanyRlsScoped
        # After the RLS scope, so audit rows are written inside the link's company.
        include Auditable
        # Inside the RLS scope: the acceptance is read from the link's audit rows.
        before_action :require_current_terms_acceptance!

        TERMS_ACCEPTANCE_REQUIRED = {
          error: "Agree to the updated Employee App Terms and Privacy Notice to continue.",
          code: "terms_acceptance_required"
        }.freeze

        private

        # After a new Terms or Privacy Notice version takes effect, the employee
        # app refuses everything for this link until the employee agrees
        # (EmployeeTermsAcceptance). Only the context read and the acceptance
        # itself skip this. Exempt: a former employee keeps read-only access
        # under the terms they last agreed to; a support view or a Clerk "act"
        # session can't agree for the employee; requests without a link
        # (listing, claiming or reactivating links) agree in their own flow.
        def require_current_terms_acceptance!
          return if @employee_link.nil? || @employee_link.former?
          return if Current.view_as_grant || @clerk_token_payload&.key?("act")
          return if EmployeeTermsAcceptance.status(@employee_link)&.fetch(:accepted) != false

          render json: TERMS_ACCEPTANCE_REQUIRED, status: :conflict
        end

        attr_reader :current_user

        def verify_employee_portal_token(token)
          PracticeSession.pass?(token) ? practice_pass_claims : super
        end

        # Set no-store before auth/link/feature checks so every non-enumerating
        # 404 returns identical caching headers regardless of where it failed.
        def set_employee_portal_no_store
          response.headers["Cache-Control"] = "no-store"
        end

        # M4-5 and other employee reads may use either a real link or the
        # grant-bound read context. Write paths always require a real link.
        def employee_access_context
          @view_as_employee_context || @employee_link
        end

        def rls_company_id
          employee_access_context&.company_id
        end

        def current_company_id
          employee_access_context&.company_id
        end

        # Every successful employee view and download is audited, not only writes.
        def audit_worthy_request?
          true
        end

        def authenticate_employee_user!
          user = verified_employee_portal_user
          return head :forbidden if @website_editor_forbidden
          if tax_portal_origin_forbidden?
            return render json: { error: "This sign-in is limited to the Tax Client Portal", code: "tax_portal_origin_forbidden" },
              status: :forbidden
          end
          if tax_client_forbidden?
            record_tax_client_employee_portal_denial!(@tax_client_denied_user)
            return render json: { error: "Tax client accounts cannot access this route", code: "tax_client_route_forbidden" },
              status: :forbidden
          end
          if employee_session_fenced?
            return render json: EmployeeLinks::SessionFence::SIGN_IN_AGAIN, status: :unauthorized
          end
          return head :not_found unless user

          @current_user = user
          set_current_employee_user(user)
        end

        def record_tax_client_employee_portal_denial!(user)
          return unless user.is_a?(User) && user.tax_client?

          TaxAuditLog.append!(
            organization_id: user.organization_id,
            actor_type: "tax_client",
            actor_user_id: user.id,
            event_category: "security",
            action: "#{controller_path}##{action_name}",
            outcome: "denied",
            http_status: 403,
            resource_type: "User",
            resource_id: user.id.to_s,
            reason: "Tax client accounts are restricted to Tax Client Portal routes and /api/v1/auth/me",
            ip_address: request.remote_ip,
            user_agent: request.user_agent,
            request_id: request.request_id,
            metadata: { code: "tax_client_route_forbidden", path: request.path }
          )
        rescue ActiveRecord::ActiveRecordError, TaxAuditLog::AppendFailed => error
          Rails.logger.warn("[TaxClientSecurity] Failed to record employee portal denial for user=#{user.id}: #{error.message}")
        end

        # Live (non-demo) employee portal paths fail closed with 403 if runtime
        # RLS enforcement or global MFA drifts off (WISP G-20). Runs before
        # require_employee_link!; only when drift is active does it resolve the
        # target company from the requested link (scoped strictly to @current_user)
        # or tenant subdomain, returning the exact same 403 payload whether a live
        # link ID exists or not so link existence is never enumerated.
        def require_live_runtime_protections!
          reasons = EmployeeAppSwitch::Enforcement.live_runtime_reasons
          return if reasons.empty?

          company = live_protection_target_company
          return if company&.demo?

          EmployeeAppSwitch::Enforcement.record_live_denial!(
            company: company,
            user: Current.real_user || @current_user,
            surface: Current.view_as_grant ? "view_as" : "employee_portal",
            reasons: reasons,
            request: request
          )
          render json: EmployeeAppSwitch::Enforcement.unavailability_payload, status: :forbidden
        end

        def live_protection_target_company
          return Current.view_as_grant.company if Current.view_as_grant

          link_id = request.headers["X-Employee-Link-Id"]
          if @current_user && link_id&.match?(/\A[1-9]\d{0,18}\z/) && link_id.to_i <= 2**63 - 1
            link_company = TenantScope.as_system(reason: "Resolve employee link company for live runtime protection check") do
              @current_user.employee_account_links.portal_eligible.includes(:company).find_by(id: link_id)&.company
            end
            return link_company if link_company
          end

          origin_company_id = TenantSubdomainRegistry.enabled_origin_company_id(request_origin) ||
            TenantSubdomainRegistry.enabled_origin_company_id(@clerk_token_payload&.fetch("azp", nil))
          if origin_company_id
            origin_company = Company.find_by(id: origin_company_id)
            return origin_company if origin_company
          end

          @current_user&.company
        rescue StandardError
          @current_user&.company
        end

        # A demo company running under the early-access waiver (database RLS
        # not yet enforced) is served only while THIS process runs the RLS
        # guard in raise mode as the restricted role; otherwise it looks like
        # no link at all. A demo link's session is already pinned to the
        # demo's own subdomain, and a browser request must come from it
        # (EmployeeLinks.openable?, checked again here for the resolved link).
        def require_guarded_demo_process!
          company = employee_access_context&.company
          return unless company
          return head :not_found unless EmployeeAppSwitch::Enforcement.demo_request_allowed?(company)
          return unless @employee_link

          head :not_found unless EmployeeLinks.demo_origin_allowed?(company, request_origin)
        end

        def request_origin
          request.headers["Origin"]
        end

        def require_employee_link!
          return if Current.view_as_grant

          link_id = request.headers["X-Employee-Link-Id"]
          unless link_id&.match?(/\A[1-9]\d{0,18}\z/) && link_id.to_i <= 2**63 - 1
            return head :not_found
          end

          azp = @clerk_token_payload["azp"]
          @employee_link = TenantScope.as_system(reason: "Resolve employee link for verified Clerk user") do
            link = @current_user.employee_account_links.portal_eligible.find_by(id: link_id)
            link if link && EmployeeLinks.openable?(@current_user, link, azp: azp, origin: request_origin)
          end
          return head :not_found unless @employee_link

          Current.company_id = @employee_link.company_id
        end
      end
    end
  end
end
