# frozen_string_literal: true

module Api
  module V1
    module Admin
      # Site location rules for phone punches (p3.03, #876): site pins, radii
      # and the company's phone clock-in location policy. Client configuration
      # access reads and changes them; a "Sign in as" session can read only.
      class TimekeepingLocationRulesController < BaseController
        include RecentVerification

        prepend_before_action { response.headers["Cache-Control"] = "private, no-store" }
        rescue_from ModuleSwitch::Off, with: :render_module_switched_off
        rescue_from Timekeeping::SiteLocationRules::Error, with: :render_rules_error

        before_action :require_module_enabled!
        before_action :refuse_impersonation!, except: :show

        def show
          render json: service.payload(company: current_company, can_manage: !impersonated_session?)
        end

        def update_policy
          skip_default_audit_log!
          policy = service.update_policy!(company: current_company, params: policy_params, authorize: write_authorizer)
          render json: { policy: policy }
        end

        def update_site
          skip_default_audit_log!
          site = service.update_site_pin!(company: current_company, site_id: params[:id], params: pin_params, authorize: write_authorizer)
          render json: { site: site }
        end

        def clear_site
          skip_default_audit_log!
          site = service.clear_site_pin!(company: current_company, site_id: params[:id], authorize: write_authorizer)
          render json: { site: site }
        end

        def place_search
          skip_default_audit_log!
          results = Timekeeping::PlaceSearch.search(params[:q])
          render json: { results: results }
        rescue Timekeeping::PlaceSearch::Error => error
          status = case error.code
          when "invalid_query" then :unprocessable_entity
          when "place_search_rate_limited" then :too_many_requests
          else :service_unavailable
          end
          render json: { code: error.code, error: error.message }, status: status
        end

        private

        def service
          @service ||= Timekeeping::SiteLocationRules.new
        end

        def require_module_enabled!
          return if current_company && ModuleSwitch.on?(current_company, Timekeeping::PhoneClock::SWITCH_KEY)

          render_module_switched_off
        end

        def refuse_impersonation!
          return unless impersonated_session?

          render json: { code: "impersonation_forbidden", error: "Exit Sign in as before changing site location rules." }, status: :forbidden
        end

        def write_authorizer
          ->(locked_company) { revalidate_current_company_write_access!(company: locked_company) }
        end

        def policy_params
          params.permit(:enforcement, :unavailable_action)
        end

        def pin_params
          params.permit(:latitude, :longitude, :radius_meters, :label)
        end

        def render_module_switched_off
          render json: { code: "module_switched_off", error: "Phone clock is switched off for this company." }, status: :not_found
        end

        def render_rules_error(error)
          render json: { code: error.code, error: error.message }, status: error.status
        end
      end
    end
  end
end
