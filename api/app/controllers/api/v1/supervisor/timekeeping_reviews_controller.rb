# frozen_string_literal: true

module Api
  module V1
    module Supervisor
      # Team shift review for a company-scoped time supervisor (#874). The same
      # ShiftReview service as staff review: review-group scope and the
      # self-review refusal are enforced there on every read and write.
      # Employer exception attestation stays a staff action.
      class TimekeepingReviewsController < BaseController
        include TimekeepingReviewActions
      end
    end
  end
end
