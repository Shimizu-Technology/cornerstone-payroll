# frozen_string_literal: true

module Api
  module V1
    module Admin
      # Staff kiosk PIN help (#877) for every active kiosk worker in the company.
      class TimekeepingKioskPinsController < BaseController
        include KioskPinHelpActions

        private

        def pin_help_scope
          Timekeeping::KioskPinHelp::STAFF_SCOPE
        end

        def pin_help_authorizer
          ->(locked_company) { revalidate_current_company_write_access!(company: locked_company) }
        end
      end
    end
  end
end
