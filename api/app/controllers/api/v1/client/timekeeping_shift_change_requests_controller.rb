# frozen_string_literal: true

module Api
  module V1
    module Client
      # Workers' change requests in Shift Review (AP-6).
      class TimekeepingShiftChangeRequestsController < TimekeepingBaseController
        include TimekeepingShiftChangeReviewActions
      end
    end
  end
end
