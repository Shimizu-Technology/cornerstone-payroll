# frozen_string_literal: true

module Api
  module V1
    module Supervisor
      # Workers' change requests in Shift Review (AP-6).
      class TimekeepingShiftChangeRequestsController < BaseController
        include TimekeepingShiftChangeReviewActions
      end
    end
  end
end
