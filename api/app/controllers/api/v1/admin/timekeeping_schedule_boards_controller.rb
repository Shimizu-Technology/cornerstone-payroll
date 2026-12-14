# frozen_string_literal: true

module Api
  module V1
    module Admin
      class TimekeepingScheduleBoardsController < BaseController
        include TimekeepingScheduleBoardsActions
      end
    end
  end
end
