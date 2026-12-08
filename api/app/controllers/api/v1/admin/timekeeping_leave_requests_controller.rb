# frozen_string_literal: true

module Api
  module V1
    module Admin
      # Firm staff review of worker leave requests (#878).
      class TimekeepingLeaveRequestsController < BaseController
        include TimekeepingLeaveReviewActions
      end
    end
  end
end
