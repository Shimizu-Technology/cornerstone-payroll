# frozen_string_literal: true

module Api
  module V1
    module Supervisor
      # Leave requests from workers in a time supervisor's own review groups
      # (#878). The same service as staff review; review-group scope and the
      # self-review refusal are enforced there on every read and write.
      class TimekeepingLeaveRequestsController < BaseController
        include TimekeepingLeaveReviewActions
      end
    end
  end
end
