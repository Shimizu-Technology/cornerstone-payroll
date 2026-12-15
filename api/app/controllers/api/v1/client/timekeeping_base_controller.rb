# frozen_string_literal: true

module Api
  module V1
    module Client
      # BaseController supplies ClientPortalAccess, explicit company access
      # and CompanyRlsScoped (TenantScope.with_company for this request).
      class TimekeepingBaseController < BaseController
        include RecentVerification

        prepend_before_action { response.headers["Cache-Control"] = "private, no-store" }
        before_action :require_client_timekeeping!

        private

        def timekeeping_audience
          :client
        end

        def require_client_timekeeping!
          unless request.headers["X-Company-Id"].present? && Timekeeping::ClientAccess.manager?(current_user, current_company)
            return render json: { error: "Timekeeping manager access required." }, status: :forbidden
          end

          # Each action also enforces its own switch gate. Only existing
          # kiosk safety actions are available after a pause.
          unless Timekeeping::Kiosk.manageable_while_paused?(current_company)
            return render json: { code: "module_switched_off", error: "Phone clock is switched off for this company." }, status: :not_found
          end
          PlatformEntitlements.require_switch!(current_company, Timekeeping::PhoneClock::SWITCH_KEY)
          return if request.get? || request.head?

          if impersonated_session? || request.headers[ViewAsGrant::HEADER].present?
            return render json: { code: "impersonation_forbidden", error: "Exit Sign in as before changing time." }, status: :forbidden
          end
          Current.prevent_view_as_side_effects!
        end

        def revalidate_current_company_write_access!(company:)
          actor = revalidate_client_company_write_access!
          unless company.id == current_company.id && Timekeeping::ClientAccess.available?(actor, company, history: true, write: true)
            raise ClientPortalAccess::CompanyWriteAccessChanged
          end
          actor
        end
      end
    end
  end
end
