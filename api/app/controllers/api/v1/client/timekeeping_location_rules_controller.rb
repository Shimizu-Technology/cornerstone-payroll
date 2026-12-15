# frozen_string_literal: true

module Api
  module V1
    module Client
      class TimekeepingLocationRulesController < TimekeepingBaseController
        include TimekeepingLocationRulesActions
      end
    end
  end
end
