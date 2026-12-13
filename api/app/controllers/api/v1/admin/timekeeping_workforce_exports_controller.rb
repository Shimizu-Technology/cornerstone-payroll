# frozen_string_literal: true

module Api
  module V1
    module Admin
      # Staff workforce hours exports (#883) for the review groups the staff
      # reviewer is assigned to. Staff may scope by a pay period's dates.
      class TimekeepingWorkforceExportsController < BaseController
        include ManagedTimekeepingWorkforceExportsActions
      end
    end
  end
end
