# frozen_string_literal: true

module Api
  module V1
    module Admin
      module Organizations
        # Organization-scoped Website Admin API (#986).
        # Accessible strictly to org_admin / super_admin for an active
        # organization permitted org.website (entitled or implied via
        # org.firm_ops / org.tax_practice). Runs inside TenantScope.with_website_org
        # without ever setting app.current_company_id or entering CompanyRlsScoped.
        class WebsiteController < Api::V1::Admin::Website::BaseController
          before_action :load_and_authorize_organization!
          # Rollback and domain checks call DNS and the static host, so they
          # open their own short Website scopes instead.
          around_action :with_website_scope, except: %i[rollback_release verify_domain]

          private

          def load_and_authorize_organization!
            unless StaffRolePolicy.allowed?(current_user, :manage_organization_modules) &&
                current_user.payroll_access_allowed?
              return render json: { error: StaffRolePolicy.error_message(:manage_organization_modules) }, status: :forbidden
            end

            org_id = positive_bigint_param(params[:organization_id])
            return render json: { error: "Organization not found" }, status: :not_found unless org_id

            header = request.headers["X-Organization-Id"].presence
            if header && header.to_s != org_id.to_s
              return render json: { error: "You do not have access to this organization" }, status: :forbidden
            end

            unless current_user.super_admin? || current_user.organization_id == org_id
              return render json: { error: "You do not have access to this organization" }, status: :forbidden
            end

            @website_organization = Organization.find_by(id: org_id)
            return render json: { error: "Organization not found" }, status: :not_found unless @website_organization

            unless @website_organization.active?
              return render json: { error: "Organization is inactive", code: "organization_inactive" }, status: :forbidden
            end

            @website_runtime_state = WebsiteDomainService.org_runtime_state(@website_organization.id)
            unless @website_runtime_state&.fetch(:permitted)
              render json: {
                error: "Website isn't in this organization's plan.",
                code: PlatformEntitlements::ModuleNotEntitled::CODE,
                module_key: "org.website",
                enforcement_scope: "organization"
              }, status: :forbidden
            end
          end

          def with_website_scope(&)
            TenantScope.with_website_org(@website_organization.id, &)
          end

          def website_scope_kind
            "organization"
          end

          def website_organization_id
            @website_organization.id
          end

          def website_company_id
            nil
          end

          def website_runtime_state
            @website_runtime_state
          end

          def scoped_site
            TenantSite.org_scoped.for_organization(@website_organization.id).first
          end

          # /portal on the firm's site sends visitors to its branded Tax Client
          # Portal host, when the firm has set a portal host label.
          def website_portal_url
            TaxPortalOriginRegistry.portal_origin(@website_organization.portal_host_label)
          end

          def claim_scoped_domain!(site:, hostname:)
            WebsiteDomainService.create_org_domain!(
              organization: @website_organization,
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
