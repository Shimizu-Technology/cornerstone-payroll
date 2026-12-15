# frozen_string_literal: true

module Api
  module V1
    module Client
      class TimekeepingKioskPinsController < TimekeepingBaseController
        include KioskPinHelpActions

        private

        def pin_help_scope
          Timekeeping::KioskPinHelp::CLIENT_SCOPE
        end

        def pin_help_authorizer
          ->(locked_company) { revalidate_current_company_write_access!(company: locked_company) }
        end
      end
    end
  end
end
