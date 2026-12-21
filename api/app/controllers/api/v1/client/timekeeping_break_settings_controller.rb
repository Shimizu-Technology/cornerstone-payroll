# frozen_string_literal: true

module Api
  module V1
    module Client
      class TimekeepingBreakSettingsController < TimekeepingBaseController
        rescue_from Timekeeping::PolicySettings::Error, with: :render_policy_error
        before_action { require_open_clock!(current_company) }

        def show
          render json: Timekeeping::PolicySettings.break_settings(current_company)
        end

        def update
          skip_default_audit_log!
          input = request.request_parameters
          render json: Timekeeping::PolicySettings.update_break_settings!(
            company: current_company,
            attributes: input["settings"],
            expected_version: input["expected_version"],
            authorize: write_authorizer
          )
        end

        # Company-defined break types (W-B): the whole list, versioned with
        # the policy.
        def break_types
          skip_default_audit_log!
          input = request.request_parameters
          render json: Timekeeping::PolicySettings.update_break_types!(
            company: current_company,
            break_types: input["break_types"],
            expected_version: input["expected_version"],
            authorize: write_authorizer
          )
        end

        private

        # The base also admits paused companies for kiosk safety actions.
        def require_open_clock!(company)
          return if ModuleSwitch.on?(company, Timekeeping::PhoneClock::SWITCH_KEY)

          raise Timekeeping::PolicySettings::Error.new("module_switched_off", "Phone clock is switched off for this company.", status: :not_found)
        end

        def write_authorizer
          lambda do |company|
            require_open_clock!(company)
            revalidate_current_company_write_access!(company: company)
          end
        end

        def render_policy_error(error)
          render json: { code: error.code, error: error.message }, status: error.status
        end
      end
    end
  end
end
