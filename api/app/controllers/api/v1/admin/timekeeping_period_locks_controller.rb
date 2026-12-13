# frozen_string_literal: true

module Api
  module V1
    module Admin
      # Timekeeping period locks (p2.09): list, lock a reviewed date range, and
      # the audited unlock. Timekeeping::PeriodLocks decides who may do each.
      class TimekeepingPeriodLocksController < BaseController
        include TimekeepingPeriodLocksActions
      end
    end
  end
end
