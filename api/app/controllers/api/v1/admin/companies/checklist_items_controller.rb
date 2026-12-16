# frozen_string_literal: true

module Api
  module V1
    module Admin
      module Companies
        # One company's custom close-out checklist: inherited firm templates,
        # the company's changes to them, and its own items. Access is decided
        # against the company in the URL, never a stale X-Company-Id header,
        # so delegated Client management authorizes against that company.
        class ChecklistItemsController < BaseController
          prepend_before_action { response.headers["Cache-Control"] = "private, no-store" }
          skip_before_action :enforce_test_workspace_access!, :enforce_contained_company_safety!,
            :enforce_high_impact_role_policy!
          before_action :forbid_view_as_write!, only: %i[update]
          before_action :forbid_write_maintenance!, only: %i[update]
          before_action :load_checklist_company!
          before_action :enforce_high_impact_role_policy!

          # GET /api/v1/admin/companies/:company_id/checklist_items
          def show
            skip_default_audit_log!
            render json: CloseoutChecklists::CompanyOverridesService.status_for(@checklist_company)
          end

          # PATCH /api/v1/admin/companies/:company_id/checklist_items
          # expected_revision (optional): the revision the editor loaded; a
          # stale one answers 409 and saves nothing.
          def update
            skip_default_audit_log!
            unless params.key?(:items)
              return render json: { error: "Send the company's checklist items as a list" }, status: :unprocessable_content
            end

            service = CloseoutChecklists::CompanyOverridesService
            expected_revision = params.key?(:expected_revision) ? params[:expected_revision] : service::UNCHECKED
            service.update!(@checklist_company, actor: current_user, items: params[:items], expected_revision: expected_revision)
            render json: service.status_for(@checklist_company.reload)
          rescue CloseoutChecklists::CompanyOverridesService::StaleRevision => error
            render json: { code: "stale_closeout_checklist_revision", error: error.message, current_revision: error.current_revision },
              status: :conflict
          rescue CloseoutChecklists::CompanyOverridesService::Forbidden => error
            render json: { error: error.message }, status: :forbidden
          rescue CloseoutChecklists::CompanyOverridesService::Invalid, ActiveRecord::RecordInvalid => error
            render json: { error: error.message }, status: :unprocessable_content
          rescue ModuleSwitch::OrganizationChanged
            render json: { error: "This client moved to another organization. Reload and try again." }, status: :conflict
          end

          private

          def forbid_view_as_write!
            return unless Current.view_as_grant

            render json: {
              error: "Checklist items cannot be changed while viewing as another user.",
              code: "view_as_forbidden"
            }, status: :forbidden
          end

          def forbid_write_maintenance!
            render_write_maintenance if WriteMaintenance.enabled?
          end

          # Treat a header outside the user's tenant as a missing resource.
          def require_explicit_company_access
            return if Current.view_as_grant || current_user.nil?

            requested = request.headers["X-Company-Id"]
            return if requested.nil?

            @current_company_id = authorized_explicit_company_id(requested)
            render json: { error: "Company not found" }, status: :not_found unless @current_company_id
          end

          def rls_company_id
            requested = params[:company_id].to_s
            return unless requested.match?(/\A[1-9]\d{0,18}\z/) && requested.to_i <= 2**63 - 1
            return unless current_user&.can_access_company?(requested.to_i)
            return if request.headers["X-Company-Id"].present? && current_company_id != requested.to_i

            requested
          end

          def load_checklist_company!
            company_id = rls_company_id
            company_id = nil if Current.view_as_grant && company_id.to_i != Current.view_as_grant.company_id
            @checklist_company = Company.find_by(id: company_id) if company_id
            return render json: { error: "Company not found" }, status: :not_found unless @checklist_company

            enforce_checklist_company_access!
          end

          def enforce_checklist_company_access!
            if @checklist_company.test_workspace?
              unless TestWorkspaceAccessPolicy.allowed?(
                user: current_user,
                company: @checklist_company,
                request_method: request.request_method,
                capability: StaffRolePolicy.capability_for(controller_path: controller_path, action_name: action_name),
                controller_path: controller_path,
                action_name: action_name
              )
                return render json: {
                  error: @checklist_company.demo? ? Company::DEMO_ACCESS_DENIED_MESSAGE : "Your test workspace access does not allow this action"
                }, status: :forbidden
              end

              if @checklist_company.migration_rehearsal_status != "ready"
                return render json: {
                  error: "This test workspace is still being prepared. Try again after its verified copy is ready."
                }, status: :conflict
              end
            end

            return unless @checklist_company.contained?
            return unless TestWorkspaceSafetyPolicy.blocked?(
              controller_path: controller_path,
              action_name: action_name,
              request_method: request.request_method,
              demo: @checklist_company.demo?,
              legacy_demo: @checklist_company.legacy_demo?
            )

            message = if @checklist_company.demo?
              Company::DEMO_UNAVAILABLE_MESSAGE
            else
              "A practice company (test workspace) is selected, so this option is turned off. Test workspaces cannot issue checks, move money, commit payroll, or produce filing-ready records."
            end
            render json: { error: message, code: Company::CONTAINED_COMPANY_RESTRICTED_CODE }, status: :forbidden
          end
        end
      end
    end
  end
end
