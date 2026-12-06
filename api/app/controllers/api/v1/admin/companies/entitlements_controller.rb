# frozen_string_literal: true

module Api
  module V1
    module Admin
      module Companies
        # A company's current plan, add-ons, payer, enforcement mode and
        # effective modules. Read-only. Access is decided against the company
        # in the URL, never a stale X-Company-Id workspace header.
        class EntitlementsController < BaseController
          prepend_before_action { response.headers["Cache-Control"] = "private, no-store" }
          skip_before_action :enforce_high_impact_role_policy!
          before_action :load_entitlement_company!
          before_action :enforce_high_impact_role_policy!

          def show
            view = PlatformEntitlements.for_company(@entitlement_company)
            render json: PlatformEntitlements::Presenter.company(view)
          end

          private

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

          def load_entitlement_company!
            company_id = rls_company_id
            company_id = nil if Current.view_as_grant && company_id.to_i != Current.view_as_grant.company_id
            @entitlement_company = Company.find_by(id: company_id) if company_id
            return render json: { error: "Company not found" }, status: :not_found unless @entitlement_company
            return unless @entitlement_company.test_workspace?

            return if TestWorkspaceAccessPolicy.allowed?(
              user: current_user,
              company: @entitlement_company,
              request_method: request.request_method,
              capability: StaffRolePolicy.capability_for(controller_path: controller_path, action_name: action_name),
              controller_path: controller_path,
              action_name: action_name
            )

            render json: { error: @entitlement_company.demo? ? Company::DEMO_ACCESS_DENIED_MESSAGE : "Your test workspace access does not allow this action" },
              status: :forbidden
          end
        end
      end
    end
  end
end
