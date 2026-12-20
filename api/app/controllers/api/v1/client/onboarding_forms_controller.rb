# frozen_string_literal: true

module Api
  module V1
    module Client
      # The forms tracker (OnboardingFormTrackerActions).
      class OnboardingFormsController < BaseController
        include OnboardingFormTrackerActions
      end
    end
  end
end
