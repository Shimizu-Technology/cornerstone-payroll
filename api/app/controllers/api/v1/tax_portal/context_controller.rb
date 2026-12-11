# frozen_string_literal: true

module Api
  module V1
    module TaxPortal
      # Authenticated Tax Client Portal bootstrap context (#983).
      # Runs inside TenantScope.with_tax_portal(link.organization_id, link.tax_client_id, link_id: link.id)
      # and audits reads fail-closed into tax_audit_logs.
      class ContextController < BaseController
        def show
          tax_audit(
            "read",
            resource_type: "TaxClientAccountLink",
            resource_id: current_portal_link.id.to_s
          )

          render json: {
            user: {
              id: current_user.id,
              email: current_user.email,
              name: current_user.name,
              role: current_user.role
            },
            organization: {
              id: portal_organization.id,
              name: portal_organization.name,
              portal_host_label: portal_organization.portal_host_label,
              portal_url: TaxPortalOriginRegistry.portal_origin(portal_organization.portal_host_label)
            },
            active_link: serialize_link(current_portal_link),
            links: portal_links.map { |link| serialize_link(link) }
          }
        end

        private

        def serialize_link(link)
          {
            id: link.id,
            organization_id: link.organization_id,
            organization_name: link.organization_name,
            portal_host_label: link.portal_host_label,
            portal_url: link.portal_url,
            tax_client_id: link.tax_client_id,
            relationship: link.relationship,
            authorization_basis: link.authorization_basis,
            notification_preference: link.notification_preference,
            accepted_at: link.accepted_at&.iso8601
          }
        end
      end
    end
  end
end
