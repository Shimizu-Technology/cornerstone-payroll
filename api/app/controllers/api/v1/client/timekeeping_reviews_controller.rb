# frozen_string_literal: true

module Api
  module V1
    module Client
      class TimekeepingReviewsController < TimekeepingBaseController
        include ManagedTimekeepingReviewsActions
      end
    end
  end
end
