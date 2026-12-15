# frozen_string_literal: true

module Api
  module V1
    module Supervisor
      # A time supervisor's activity history (#883): shift events in its
      # review groups and its own downloads only.
      class TimekeepingActivityHistoryController < BaseController
        include TimekeepingActivityHistoryActions
      end
    end
  end
end
