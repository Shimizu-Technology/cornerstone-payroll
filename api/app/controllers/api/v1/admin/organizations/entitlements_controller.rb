# frozen_string_literal: true

module Api
  module V1
    module Admin
      module Organizations
        # An organization's entitlements, capacity against its limits, and the
        # plan of every company it manages. Runs under a system tenant scope,
        # so the organization is checked explicitly: a super admin may read
        # any organization, everyone else only their own.
        class EntitlementsController < BaseController
          prepend_before_action { response.headers["Cache-Control"] = "private, no-store" }
          before_action :forbid_view_as!

          def show
            organization = target_organization
            return unless organization

            organization_view = PlatformEntitlements.for_organization(organization)
            companies = organization.companies.order(:name, :id).to_a
            records = CompanyEntitlement.current.where(company_id: companies.map(&:id)).index_by(&:company_id)
            managed = companies.map do |company|
              view = PlatformEntitlements::CompanyView.new(company, (records[company.id] unless company.practice_copy?), organization_view)
              PlatformEntitlements::Presenter.managed_company(view)
            end

            render json: PlatformEntitlements::Presenter.organization(organization_view).merge(
              organization_name: organization.name, companies: managed
            )
          end

          private

          def rls_system_reason
            "Read organization platform entitlements"
          end

          def forbid_view_as!
            return unless Current.view_as_grant

            render json: { error: "Organization entitlements aren't available while viewing as another user.", code: "view_as_forbidden" },
              status: :forbidden
          end

          def target_organization
            raw_id = params[:organization_id].to_s
            unless raw_id.match?(/\A[1-9]\d{0,18}\z/) && raw_id.to_i <= 2**63 - 1
              render json: { error: "Organization not found" }, status: :not_found
              return
            end

            header = request.headers["X-Organization-Id"].presence
            if header && header.to_s != raw_id
              render json: { error: "You do not have access to this organization" }, status: :forbidden
              return
            end

            unless current_user.super_admin? || raw_id.to_i == current_user.organization_id
              render json: { error: "You do not have access to this organization" }, status: :forbidden
              return
            end

            organization = Organization.find_by(id: raw_id.to_i)
            unless organization
              render json: { error: "Organization not found" }, status: :not_found
              return
            end

            organization
          end
        end
      end
    end
  end
end
