# frozen_string_literal: true

module Api
  module V1
    module TaxPortal
      # Lists the authenticated user's active Tax Client Portal profile links (#983).
      # Enters TenantScope.with_tax_portal for the active link and audits reads
      # fail-closed into tax_audit_logs.
      class ProfilesController < BaseController
        def index
          tax_audit(
            "read",
            resource_type: "TaxClientAccountLink",
            resource_id: current_portal_link.id.to_s
          )

          render json: {
            active_link_id: current_portal_link.id,
            profiles: portal_links.map do |link|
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
          }
        end
      end
    end
  end
end
