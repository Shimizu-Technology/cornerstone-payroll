# frozen_string_literal: true

module Api
  module V1
    module Client
      class TimekeepingPeriodLocksController < TimekeepingBaseController
        include TimekeepingPeriodLocksActions
      end
    end
  end
end
