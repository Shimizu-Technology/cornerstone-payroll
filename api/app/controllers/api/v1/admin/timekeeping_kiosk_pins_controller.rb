# frozen_string_literal: true

module Api
  module V1
    module Admin
      # Staff kiosk PIN help (#877) for every active kiosk worker in the company.
      class TimekeepingKioskPinsController < BaseController
        include KioskPinHelpActions
        include SupportSessionRefusal

        PIN_SUPPORT_SESSION_MESSAGE = "Exit Sign in as first. A worker's kiosk PIN is changed under your own sign-in."

        # A PIN is a worker's sign-in at the kiosk: no unlock or new PIN under
        # Sign in as. (The client and supervisor versions refuse it in their
        # base controllers.) Checked after sign-in and before the typed-PIN
        # budget, so a refused reset spends none of it.
        skip_before_action :limit_typed_pins!, only: :reset
        before_action :refuse_support_session_pin_change!, only: %i[unlock reset]
        before_action :limit_typed_pins!, only: :reset

        private

        def refuse_support_session_pin_change!
          refuse_support_session!(message: PIN_SUPPORT_SESSION_MESSAGE)
        end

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
