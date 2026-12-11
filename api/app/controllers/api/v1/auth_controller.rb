# frozen_string_literal: true

module Api
  module V1
    class AuthController < ApplicationController
      include CompanyRlsScoped
      # GET /api/v1/auth/me
      # Returns the current authenticated user
      def me
        unless current_user
          return render json: { error: "Not authenticated" }, status: :unauthorized
        end

        company_ids = Current.view_as_grant ? [ current_company_id ] : current_user.accessible_company_ids
        home_company_id = if Current.view_as_grant
          current_company_id
        elsif current_user.client?
          company_ids.include?(current_user.company_id) ? current_user.company_id : nil
        elsif current_user.tax_only? || current_user.time_supervisor?
          nil
        else
          current_user.company_id
        end
        impersonated = @clerk_token_payload&.key?("act") == true
        links = (Current.view_as_grant || (current_user.tax_only? && impersonated)) ? [] : openable_employee_links
        # Tax Practice refuses View-As and Clerk-impersonated (act claim) sessions,
        # so /auth/me never advertises the workspace for either.
        tax_staff = !Current.view_as_grant && !impersonated &&
          current_user.active_tax_staff_access_grant?
        payload = {
          user: {
            id: current_user.id,
            email: current_user.email,
            name: current_user.name,
            role: current_user.role,
            client_access_level: (current_user.client_access_level if current_user.client?),
            organization_id: current_user.organization_id,
            organization_name: current_user.organization&.name,
            company_id: current_company_id,
            company_name: current_company&.name,
            home_company_id: home_company_id,
            assigned_company_ids: company_ids,
            capabilities: StaffRolePolicy.capabilities_for(current_user),
            company_capabilities: Company.where(id: company_ids).order(:id).to_h do |company|
              [ company.id.to_s, StaffRolePolicy.capabilities_for(current_user, company: company) ]
            end
          },
          roles: {
            staff: StaffRolePolicy.allowed?(current_user, :staff_workspace),
            client: current_user.client?,
            employee_links_count: links.size,
            tax_staff: tax_staff,
            # Whether the Tax Practice workspace may open (#979): only asked
            # for granted staff, so the web never sends a doomed Tax request.
            tax_workspace_active: tax_staff && tax_workspace_active?
          },
          features: current_company ? CompanyFeatures.for(current_company).summary : nil,
          entitlements: PlatformEntitlements::Presenter.auth_summary(user: current_user, company: current_company)
        }
        payload[:roles][:time_supervisor] = true if current_user.time_supervisor? && !Current.view_as_grant
        # Menu switch for a login with more than one role (p2.01 / #874 / p2.12). Each
        # destination still checks its own permission on every request.
        if current_user.tax_only? && !Current.view_as_grant
          url = TaxStaffAccess::EntranceUrl.resolve
          payload[:user][:tax_staff_entrance_url] = url if url
          unless impersonated
            employee_url = WorkspaceDestinations.employee_app_url(current_user)
            payload[:user][:employee_app_url] = employee_url if employee_url
            views = EmployeeLinks::AppUrl.employee_views_for_login(current_user)
            payload[:user][:employee_app_urls] = views if views.size > 1
            time_entry_url = WorkspaceDestinations.time_entry_url(current_user)
            payload[:user][:time_entry_url] = time_entry_url if time_entry_url
          end
        elsif !Current.view_as_grant
          if current_user.portal_employee? || current_user.time_supervisor?
            url = employee_app_url
            payload[:user][:employee_app_url] = url if url
            views = EmployeeLinks::AppUrl.employee_views_for_login(current_user)
            payload[:user][:employee_app_urls] = views if views.size > 1
          else
            url = WorkspaceDestinations.employee_app_url(current_user)
            payload[:user][:employee_app_url] = url if url
          end
          time_entry_url = WorkspaceDestinations.time_entry_url(current_user)
          payload[:user][:time_entry_url] = time_entry_url if time_entry_url
        end
        if @clerk_token_payload && MfaPolicy.required_for?(user: current_user)
          payload[:mfa_required] = true
          payload[:mfa_verified] = MfaPolicy.verified_second_factor?(@clerk_token_payload)
        end
        render json: payload
      end

      private

      # org.tax_practice.workspace on for the user's own organization, read the
      # way Tax Practice's own gate reads it (organization_module_runtime_state).
      # A scope for another organization's company reads as off.
      def tax_workspace_active?
        return false unless current_user.organization_id

        sql = ActiveRecord::Base.sanitize_sql_array([
          "SELECT ? = ANY (active_switch_keys) FROM organization_module_runtime_state(?)",
          OrganizationModuleSwitch::TAX_PRACTICE_WORKSPACE_KEY, current_user.organization_id
        ])
        ActiveRecord::Base.uncached { ActiveRecord::Base.connection.select_value(sql) } == true
      end

      def openable_employee_links
        EmployeeLinks.openable_links(current_user, azp: @clerk_token_payload&.fetch("azp", nil),
          origin: request.headers["Origin"])
      end

      def employee_app_url
        # The destination may be the only origin where the link opens (for a
        # demo). Keep the count above scoped to the current request's origin.
        EmployeeLinks::AppUrl.origin_for_login(current_user, preferred_company_id: current_company&.id)
      end

      def rls_system_reason
        "Resolve linked employee accounts for authenticated user"
      end

      # The bootstrap call answers 200 so the apps can show the recovery
      # screen, and carries the same code and message as every other MFA 403:
      # mfa_enrollment_required (set up a second factor) or mfa_required
      # (enrolled; sign in again and finish the second step).
      def render_mfa_required
        return super unless action_name == "me" && (request.get? || request.head?)

        render json: { mfa_required: true, mfa_verified: false }.merge(MfaPolicy.denial_body(@clerk_token_payload))
      end

      def allow_client_subdomain_token?
        action_name == "me"
      end
    end
  end
end
