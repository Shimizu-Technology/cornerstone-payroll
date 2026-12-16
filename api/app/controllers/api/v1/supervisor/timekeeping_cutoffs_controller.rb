# frozen_string_literal: true

module Api
  module V1
    module Supervisor
      # The active cutoff and its notice for a company-scoped time supervisor
      # (p3.06, #879). View and acknowledge only; supervisors never change it.
      class TimekeepingCutoffsController < BaseController
        include TimekeepingCutoffManagerActions

        private

        def cutoff_surface
          "supervisor"
        end
      end
    end
  end
end
