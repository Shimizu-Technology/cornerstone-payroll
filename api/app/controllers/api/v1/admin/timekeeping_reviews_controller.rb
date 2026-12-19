# frozen_string_literal: true

module Api
  module V1
    module Admin
      class TimekeepingReviewsController < BaseController
        include ManagedTimekeepingReviewsActions
      end
    end
  end
end
