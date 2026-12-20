# frozen_string_literal: true

module Api
  module V1
    module Client
      # The active cutoff for client managers (W-D). Every assigned manager
      # sees and acknowledges it; moving, resetting or ending it needs a
      # time-lock grant (Timekeeping::LockAuthority) and a fresh step-up.
      class TimekeepingCutoffsController < TimekeepingBaseController
        include TimekeepingCutoffManagerActions
        include TimekeepingCutoffChangeActions

        private

        def cutoff_surface
          "client"
        end
      end
    end
  end
end
