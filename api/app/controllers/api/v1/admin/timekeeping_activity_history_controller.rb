# frozen_string_literal: true

module Api
  module V1
    module Admin
      # Staff timekeeping activity history (#883): the review groups the
      # staff reviewer is assigned to, plus kiosk locks and access changes.
      class TimekeepingActivityHistoryController < BaseController
        include TimekeepingActivityHistoryActions
      end
    end
  end
end
