# frozen_string_literal: true

module Api
  module V1
    module Client
      class TimekeepingAssignmentsController < TimekeepingBaseController
        include TimekeepingAssignmentsActions
      end
    end
  end
end
