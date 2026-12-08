# frozen_string_literal: true

module Api
  module V1
    module Admin
      # The Roles & access guide for firm staff on a company with the phone
      # clock on (#874). Read only; the same guide supervisors see.
      class TimekeepingRolesAccessController < BaseController
        prepend_before_action { response.headers["Cache-Control"] = "private, no-store" }
        before_action :require_phone_clock!

        def show
          render json: Timekeeping::RolesAccessGuide.payload(company: current_company, viewer: current_user)
        end

        private

        def require_phone_clock!
          return if current_company && ModuleSwitch.on?(current_company, Timekeeping::PhoneClock::SWITCH_KEY)

          render json: { code: "module_switched_off", error: "Phone clock is switched off for this company." }, status: :not_found
        end
      end
    end
  end
end
