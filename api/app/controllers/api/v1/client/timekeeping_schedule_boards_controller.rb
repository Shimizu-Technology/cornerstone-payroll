# frozen_string_literal: true

module Api
  module V1
    module Client
      class TimekeepingScheduleBoardsController < TimekeepingBaseController
        include TimekeepingScheduleBoardsActions
      end
    end
  end
end
