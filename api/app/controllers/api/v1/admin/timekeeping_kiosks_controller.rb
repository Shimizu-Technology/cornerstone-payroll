# frozen_string_literal: true

module Api
  module V1
    module Admin
      class TimekeepingKiosksController < BaseController
        include TimekeepingKiosksActions
      end
    end
  end
end
