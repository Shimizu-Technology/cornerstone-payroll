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
      # firm and nothing else: no taxpayer, link or staff data. Like the rest of
      # the Tax Client Portal it fails closed (503) when Tax isolation isn't
      # ready.
      #
      # A closed or unknown portal host still needs to read its 404 or 503, so
      # those carry Access-Control-Allow-Origin for any portal-shaped origin
      # (never credentials), as TenantBrandingController does for employee
      # hosts. An open host's 200 gets its CORS headers from Rack::Cors.
      class TaxPortalBrandingController < ActionController::API
        ISOLATION_UNAVAILABLE = {
          error: "Tax Client Portal is temporarily unavailable. Try again shortly.",
          code: "tax_isolation_unavailable"
        }.freeze

        before_action { response.headers["Cache-Control"] = "no-store" }
        before_action :require_tax_isolation!

        def show
          label = portal_label(params[:host])
          origin = label && TaxPortalOriginRegistry.portal_origin(label)
          organization_id = origin && TaxPortalOriginRegistry.enabled_origin_organization_id(origin)
          organization = organization_id && TenantScope.as_system(reason: "Load public Tax Client Portal branding") do
            Organization.active.find_by(id: organization_id)
          end
          return branding_not_found unless organization

          render json: { name: organization.name, portal_host_label: label }
        end

        private

        def require_tax_isolation!
          RlsDatabase.verify_isolated_runtime!(ActiveRecord::Base.connection)
        rescue RlsDatabase::IsolatedRuntimeNotReadyError, ActiveRecord::ActiveRecordError => error
          PayrollTelemetry.log(:error, "tax_portal_branding_isolation_unavailable", error_class: error.class.name,
            request_id: request.request_id)
          allow_portal_origin
          render json: ISOLATION_UNAVAILABLE, status: :service_unavailable
        end

        def branding_not_found
          allow_portal_origin
          head :not_found
        end

        def allow_portal_origin
          origin = request.headers["Origin"]
          response.headers["Vary"] = [ response.headers["Vary"], "Origin" ].compact.join(", ")
          return unless request.get? && TaxPortalOriginRegistry.portal_shaped_origin?(origin)

          response.headers["Access-Control-Allow-Origin"] = origin
        end

        def portal_label(host)
          return nil unless host.is_a?(String) && host.length <= 253

          label = TaxPortalOriginRegistry.host_pattern&.match(host.strip.downcase.delete_suffix("."))&.[](1)
          label if TaxPortalOriginRegistry.valid_label?(label)
        end
      end
    end
  end
end
