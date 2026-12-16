# frozen_string_literal: true

module Api
  module V1
    module Client
      class TimekeepingTeamViewsController < TimekeepingBaseController
        include TimekeepingTeamViewsActions
      end
    end
  end
end
