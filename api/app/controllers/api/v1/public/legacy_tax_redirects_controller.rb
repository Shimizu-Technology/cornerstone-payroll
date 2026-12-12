# frozen_string_literal: true

module Api
  module V1
    module Public
      # Legacy cornerstone-tax URL redirector (p4.06, #998).
      #
      # GET /api/v1/public/legacy_tax_redirect?kind=<kind>&host=<site host>
      #   &legacy_id=<id>&return_to=<path>
      #
      # A migrated firm's static site sends its legacy ID and sign-in URLs
      # here (TaxMigration::LegacyRedirectManifest). Always a 302 to a page
      # TaxMigration::LegacyRedirect builds on the Payroll staff app or the
      # firm's live Tax Client Portal, never to a host the request names. An
      # unknown, non-numeric or other-firm ID gets the same 302 as any miss.
      # A portal link for a host with no live portal is a 404.
      #
      # No Clerk, no Payroll company scope and no Payroll audit: it reads only
      # legacy_tax_redirect_lookup. It fails closed (503) when the isolated
      # Tax runtime or the staff app origin isn't ready, is rate limited per
      # IP (legacy_tax_redirect/ip), and is never cached.
      class LegacyTaxRedirectsController < ActionController::API
        UNAVAILABLE = {
          error: "This link can't be opened right now. Try again shortly.",
          code: "legacy_tax_redirect_unavailable"
        }.freeze

        before_action do
          response.headers["Cache-Control"] = "private, no-store"
          response.headers["Referrer-Policy"] = "no-referrer"
        end
        before_action :require_isolated_runtime!

        def show
          location = TaxMigration::LegacyRedirect.new(request.query_parameters).location
          return head :not_found unless location

          redirect_to location, status: :found, allow_other_host: true
        rescue TaxMigration::LegacyRedirect::NotConfigured, ActiveRecord::ActiveRecordError => error
          unavailable(error)
        end

        private

        def require_isolated_runtime!
          RlsDatabase.verify_isolated_runtime!(ActiveRecord::Base.connection)
        rescue RlsDatabase::IsolatedRuntimeNotReadyError, ActiveRecord::ActiveRecordError => error
          unavailable(error)
        end

        def unavailable(error)
          PayrollTelemetry.log(:error, "legacy_tax_redirect_unavailable", error_class: error.class.name, request_id: request.request_id)
          render json: UNAVAILABLE, status: :service_unavailable
        end
      end
    end
  end
end
