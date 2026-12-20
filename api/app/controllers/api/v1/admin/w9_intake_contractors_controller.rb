# frozen_string_literal: true

module Api
  module V1
    module Admin
      # Staff side of onboarding slice 2 (W9IntakeActions). Engage and
      # quarantine need manage_client_configuration, checked by the services.
      class W9IntakeContractorsController < BaseController
        before_action -> { require_capability!(:payroll_operations) }
        include W9IntakeActions

        private

        def revalidate_intake_write_access!(action)
          revalidate_current_company_write_access!(capability: OnboardingFormAccess::STAFF_CAPABILITIES.fetch(action))
        end
      end
    end
  end
end
