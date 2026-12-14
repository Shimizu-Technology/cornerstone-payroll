# frozen_string_literal: true

module Api
  module V1
    module Supervisor
      # Kiosk PIN help (#877) for a company-scoped time supervisor: only
      # workers in their own review groups, never their own PIN. Shows worker
      # numbers and lock times, nothing about pay.
      class KioskPinsController < BaseController
        include KioskPinHelpActions

        private

        def pin_help_scope
          Timekeeping::KioskPinHelp::SUPERVISOR_SCOPE
        end

        def pin_help_authorizer
          locked_supervisor_authorizer
        end
      end
    end
  end
end
