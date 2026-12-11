# frozen_string_literal: true

module Api
  module V1
    module Public
      # Public firm branding for a branded Tax Client Portal host (#990, p3.09),
      # so the portal can show the firm's name before anyone signs in.
      #
      # GET /api/v1/public/tax_portal_branding?host=<label>.portal.<base domain>
      #
      # Answers only for a host whose organization is active with
      # org.tax_practice.client_portal on (TaxPortalOriginRegistry); every other
      # host, including a malformed one, is the same empty 404. It names the
      # firm and nothing else: no taxpayer, link or staff data.
      class TaxPortalBrandingController < ActionController::API
        def show
          response.headers["Cache-Control"] = "no-store"

          label = portal_label(params[:host])
          origin = label && TaxPortalOriginRegistry.portal_origin(label)
          organization_id = origin && TaxPortalOriginRegistry.enabled_origin_organization_id(origin)
          organization = organization_id && TenantScope.as_system(reason: "Load public Tax Client Portal branding") do
            Organization.active.find_by(id: organization_id)
          end
          return head :not_found unless organization

          render json: { name: organization.name, portal_host_label: label }
        end

        private

        def portal_label(host)
          return nil unless host.is_a?(String) && host.length <= 253

          label = TaxPortalOriginRegistry.host_pattern&.match(host.strip.downcase.delete_suffix("."))&.[](1)
          label if TaxPortalOriginRegistry.valid_label?(label)
        end
      end
    end
  end
end
