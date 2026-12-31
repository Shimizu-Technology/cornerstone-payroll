# frozen_string_literal: true

module Api
  module V1
    module Admin
      class BaseController < ApplicationController
        include CompanyRlsScoped
        include Auditable
        include ExplicitCompanyAccess
        include FirmOperationsWriteGuard

        class CompanyWriteAccessChanged < StandardError; end
        rescue_from CompanyWriteAccessChanged do
          render json: {
            error: "This client workspace is unavailable or your access has changed. Your changes were not saved. Select the intended client after your access is restored.",
            code: "company_context_unavailable"
          }, status: :forbidden
        end

        rescue_from HoursSources::Write::Conflict do |error|
          render json: { error: error.message, code: "hours_source_conflict", hours_source_conflict: error.details }, status: :conflict
        end

        rescue_from PayrollHoursLimit::ConfirmationRequired do |error|
          render json: { error: error.message, code: "high_hours_confirmation_required", high_hours_question: error.question },
            status: :unprocessable_entity
        end

        # Raised inside the pay-run lock, so the transaction has rolled back.
        rescue_from PayPeriodWorksheetDrafts::Error do |error|
          render json: error.as_json, status: error.status
        end

        before_action :require_staff_access!
        before_action :enforce_finance_context!
        before_action :enforce_finance_book_context!
        before_action :enforce_company_access!
        before_action :enforce_test_workspace_access!
        before_action :enforce_contained_company_safety!
        before_action :enforce_high_impact_role_policy!
        before_action :enforce_firm_ops_entitlement!, if: :firm_ops_request?

        private

        def timekeeping_audience
          :staff
        end

        def high_hours_confirmation(employee_id)
          confirmations = params[:high_hours_confirmations]
          row = confirmations[employee_id.to_s] if confirmations.is_a?(ActionController::Parameters)
          return unless row.is_a?(ActionController::Parameters)

          row.permit(:regular, :overtime, :holiday, :time_off,
            wage_rates: [ :employee_wage_rate_id, :label, :regular_hours, :overtime_hours, :holiday_hours ])
        end

        def hours_source_write
          @hours_source_write ||= begin
            choices = params.permit(hours_source_choices: {})[:hours_source_choices]&.to_h.to_h
              .select { |_employee_id, choice| choice.is_a?(Hash) && choice["token"].is_a?(String) }
            payload = request.media_type == "application/json" ? JSON.parse(request.raw_post.presence || "{}") : request.request_parameters
            operation = Digest::SHA256.hexdigest([ request.request_method, request.path, request.query_string, payload.except("hours_source_choices", "high_hours_confirmations") ].to_json)
            HoursSources::Write.new(actor: current_user, choices: choices, operation: operation)
          end
        end

        def rls_system_reason
          "Organization finance book operations" if finance_request?
        end

        def firm_ops_request?
          PlatformEntitlements::FirmOperations.controller?(controller_path)
        end

        # Finance requests name their organization; company-scoped Firm
        # Operations surfaces (general transmittals) act for the selected
        # company's organization.
        def firm_ops_organization
          finance_request? ? current_organization : current_company&.organization
        end

        # Call after locking the company, inside the business write transaction.
        # Use fresh identity/assignment records instead of a request's memoized
        # access list so expiry or revocation cannot race an employee save.
        def revalidate_current_company_write_access!(company: current_company, capability: nil)
          actor = User.lock.find_by(id: current_user&.id)
          company.company_assignments.where(user_id: actor&.id).lock.load if company
          capability ||= StaffRolePolicy.capability_for(controller_path: controller_path, action_name: action_name)
          allowed = StaffRolePolicy.allowed?(actor, :staff_workspace) &&
            (!capability || StaffRolePolicy.allowed?(actor, capability, company: company)) &&
            actor&.payroll_access_allowed? && company && actor.can_access_company?(company.id) &&
            TestWorkspaceAccessPolicy.allowed?(user: actor, company: company, request_method: request.request_method, capability: capability)
          raise CompanyWriteAccessChanged unless allowed

          actor
        end

        def enforce_finance_context!
          return unless finance_request?

          raw_organization_id = request.headers["X-Organization-Id"].presence
          if raw_organization_id
            unless raw_organization_id.to_s.match?(/\A[1-9]\d*\z/)
              return render json: { error: "Invalid organization context" }, status: :unprocessable_entity
            end

            organization = Organization.find_by(id: raw_organization_id.to_i)
            return render json: { error: "Organization not found" }, status: :not_found unless organization
            unless current_user.super_admin? || organization.id == current_user.organization_id
              return render json: { error: "You do not have access to this organization" }, status: :forbidden
            end
          end

          raw_company_id = request.headers["X-Company-Id"].presence
          return unless raw_company_id

          unless raw_company_id.to_s.match?(/\A[1-9]\d*\z/)
            return render json: { error: "Invalid company context" }, status: :unprocessable_entity
          end

          company = Company.find_by(id: raw_company_id.to_i)
          return render json: { error: "Company not found" }, status: :not_found unless company
          unless current_user.can_access_company?(company.id)
            return render json: { error: "You do not have access to this company" }, status: :forbidden
          end
          if raw_organization_id && company.organization_id != raw_organization_id.to_i
            render json: { error: "Company does not belong to the selected organization" }, status: :unprocessable_entity
          end
        end

        def enforce_finance_book_context!
          return unless finance_request?
          return if controller_path == "api/v1/admin/finance_books"

          books = FinanceBook.active.accessible_to(current_user).where(organization_id: current_organization_id)
          raw_id = request.headers["X-Finance-Book-Id"].presence
          if raw_id.blank?
            return render json: { error: "Select a financial book" }, status: :unprocessable_entity unless books.one?

            @current_finance_book = books.first
          else
            unless raw_id.to_s.match?(/\A[1-9]\d*\z/)
              return render json: { error: "Invalid financial book context" }, status: :unprocessable_entity
            end
            @current_finance_book = books.find_by(id: raw_id.to_i)
            return render json: { error: "Financial book not found" }, status: :not_found unless @current_finance_book
          end

          if @current_finance_book.company_id && !current_user.can_access_company?(@current_finance_book.company_id)
            return render json: { error: "You do not have access to this financial book" }, status: :forbidden
          end
          response.set_header("X-Effective-Finance-Book-Id", @current_finance_book.id.to_s)
        end

        def current_finance_book
          @current_finance_book
        end

        # Allow organization admins, managers, and accountants to access the admin namespace.
        def require_staff_access!
          unless StaffRolePolicy.allowed?(current_user, :staff_workspace)
            render json: { error: "Staff access required" }, status: :forbidden
          end
        end

        def enforce_high_impact_role_policy!
          capability = StaffRolePolicy.capability_for(
            controller_path: controller_path,
            action_name: action_name
          )
          return unless capability

          require_capability!(capability)
        end

        def enforce_test_workspace_access!
          return unless current_company&.test_workspace?

          capability = StaffRolePolicy.capability_for(
            controller_path: controller_path,
            action_name: action_name
          )
          return if TestWorkspaceAccessPolicy.allowed?(
            user: current_user,
            company: current_company,
            request_method: request.request_method,
            capability: capability,
            controller_path: controller_path,
            action_name: action_name
          )

          render json: {
            error: current_company.demo? ? Company::DEMO_ACCESS_DENIED_MESSAGE : "Your test workspace access does not allow this action"
          }, status: :forbidden
        end

        def enforce_contained_company_safety!
          return unless current_company&.contained?

          if current_company.test_workspace? && current_company.migration_rehearsal_status != "ready"
            return render json: {
              error: "This test workspace is still being prepared. Try again after its verified copy is ready."
            }, status: :conflict
          end
          return unless TestWorkspaceSafetyPolicy.blocked?(controller_path: controller_path, action_name: action_name,
            request_method: request.request_method, demo: current_company.demo?, legacy_demo: current_company.legacy_demo?)

          message = if current_company.demo?
            Company::DEMO_UNAVAILABLE_MESSAGE
          elsif finance_request?
            "A practice company (test workspace) is selected, so changes to live finance books are turned off. Switch to a live client to continue."
          else
            "A practice company (test workspace) is selected, so this option is turned off. Test workspaces cannot issue checks, move money, commit payroll, or produce filing-ready records."
          end
          render json: { error: message, code: Company::CONTAINED_COMPANY_RESTRICTED_CODE }, status: :forbidden
        end

        def require_capability!(capability, error: nil)
          company = capability_company if StaffRolePolicy::DELEGATABLE_CAPABILITIES.include?(capability)
          return if StaffRolePolicy.allowed?(current_user, capability, company: company)

          render json: {
            error: error || StaffRolePolicy.error_message(capability)
          }, status: :forbidden
        end

        def capability_company
          # Company routes identify their resource independently of the header.
          target_id = if controller_path == "api/v1/admin/companies"
            params[:id]
          elsif controller_path.in?(%w[
            api/v1/admin/client_operating_profiles api/v1/admin/company_module_switches api/v1/admin/hr_offboarding_options
            api/v1/admin/companies/entitlements api/v1/admin/companies/checklist_items
          ])
            params[:company_id]
          elsif controller_path == "api/v1/admin/employee_contact_hygiene" && params[:company_id].present?
            params[:company_id]
          end
          target_id.present? ? Company.find_by(id: target_id) : current_company
        end

        def require_historical_payroll_enabled!
          return if current_company&.historical_payroll_enabled?

          render json: {
            error: "Historical payroll is not enabled for this client",
            details: {}
          }, status: :forbidden
        end

        # Backward-compatible alias
        def require_admin_or_manager!
          require_manager_or_admin!
        end

        def require_manager_or_admin!
          require_capability!(:manage_client_configuration)
        end
      end
    end
  end
end
