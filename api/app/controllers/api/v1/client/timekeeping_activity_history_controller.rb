# frozen_string_literal: true

module Api
  module V1
    module Client
      class TimekeepingActivityHistoryController < TimekeepingBaseController
        include TimekeepingActivityHistoryActions
      end
    end
  end
end
