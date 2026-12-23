# frozen_string_literal: true

module Api
  module V1
    module Admin
      module Companies
        # Company-scoped Website Admin API (#986).
        # Accessible to authorized company admins (super_admin, org_admin, admin,
        # client admins or viewers) and assigned Website editors for an
        # active non-practice-copy company permitted company.website. Runs inside
        # TenantScope.with_website_company without ever entering CompanyRlsScoped.
        class WebsiteController < Api::V1::Admin::Website::BaseController
          ALLOWED_ROLES = %w[super_admin org_admin admin client website_editor].freeze

          before_action :load_and_authorize_company!
          around_action :with_website_scope, except: %i[create_domain rollback_release verify_domain]

          private

          def load_and_authorize_company!
            unless current_user.payroll_access_allowed? && ALLOWED_ROLES.include?(current_user.role)
              return render json: { error: "Company administrator access required" }, status: :forbidden
            end

            if current_user.client_viewer? && !(request.get? || request.head?)
              return render json: { error: ClientPortalAccess::VIEW_ONLY, code: "client_view_only" }, status: :forbidden
            end

            comp_id = positive_bigint_param(params[:company_id])
            return render json: { error: "Company not found" }, status: :not_found unless comp_id

            header = request.headers["X-Company-Id"].presence
            if header && header.to_s != comp_id.to_s
              return render json: { error: "You do not have access to this company" }, status: :forbidden
            end

            unless current_user.can_access_company?(comp_id, website: true)
              return render json: { error: "You do not have access to this company" }, status: :forbidden
            end

            @website_company = Company.includes(:organization).find_by(id: comp_id)
            return render json: { error: "Company not found" }, status: :not_found unless @website_company

            if @website_company.practice_copy?
              return render json: {
                error: "Website administration is disabled for practice copies.",
                code: "practice_copy_website_prohibited"
              }, status: :forbidden
            end

            unless @website_company.active? && @website_company.organization&.active?
              return render json: { error: "Company is inactive", code: "company_inactive" }, status: :forbidden
            end

            @website_runtime_state = WebsiteDomainService.company_runtime_state(@website_company)
            unless @website_runtime_state.fetch(:permitted)
              render json: {
                error: "Website isn't in this company's plan.",
                code: PlatformEntitlements::ModuleNotEntitled::CODE,
                module_key: "company.website",
                enforcement_scope: "company"
              }, status: :forbidden
            end
          end

          def with_website_scope(&)
            TenantScope.with_website_company(@website_company.organization_id, @website_company.id, &)
          end

          def website_scope_kind
            "company"
          end

          def website_organization_id
            @website_company.organization_id
          end

          def website_company_id
            @website_company.id
          end

          def website_runtime_state
            @website_runtime_state
          end

          def scoped_site
            TenantSite.for_company(@website_company.id).for_organization(@website_company.organization_id).first
          end

          def require_site_for_domain_claim!
            with_website_scope { require_scoped_site! }
          end

          def claim_scoped_domain!(site:, hostname:)
            WebsiteDomainService.create_company_domain!(
              company: @website_company,
              site: site,
              hostname: hostname,
              actor: current_user,
              request_id: request.request_id
            )
          end
        end
      end
    end
  end
end
