# frozen_string_literal: true

module Api
  module V1
    module Admin
      class EmployeeAppRolloutsController < BaseController
        include EmployeeAppRolloutActions
        include RecentVerification

        # Replacing a phone login deletes the employee's Clerk account and
        # prints a code for a new number (EmployeeLinks::ReplacePhoneLogin),
        # so it needs the staff member's own fresh second factor, as a
        # two-step reset does, and never runs in a Sign in as session.
        before_action :require_replace_phone_step_up!, only: :change

        private

        def require_replace_phone_step_up!
          return unless params[:operation] == "replace_phone_login"

          require_direct_second_factor_verification!(
            impersonation_error: "Exit Sign in as before replacing a phone login.",
            enrollment_message: "Set up two-step sign-in on your own account before replacing a phone login."
          )
        end
      end
    end
  end
end
