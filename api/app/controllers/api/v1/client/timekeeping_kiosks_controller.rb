# frozen_string_literal: true

module Api
  module V1
    module Client
      class TimekeepingKiosksController < TimekeepingBaseController
        include TimekeepingKiosksActions
      end
    end
  end
end
