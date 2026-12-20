# frozen_string_literal: true

module Api
  module V1
    module Admin
      # The active native timekeeping cutoff for firm staff (p3.06, #879).
      # Viewing and acknowledging follow shift review access; ending, moving
      # and resetting need time-lock rights (Timekeeping::LockAuthority) and a
      # fresh step-up.
      class TimekeepingCutoffsController < BaseController
        include TimekeepingCutoffManagerActions
        include TimekeepingCutoffChangeActions

        private

        def cutoff_surface
          "staff"
        end
      end
    end
  end
end
