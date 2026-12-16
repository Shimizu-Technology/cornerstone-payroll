# frozen_string_literal: true

module Api
  module V1
    module Admin
      # Site location rules for phone punches (p3.03, #876): site pins, radii
      # and the company's phone clock-in location policy. Client configuration
      # access reads and changes them; a "Sign in as" session can read only.
      class TimekeepingLocationRulesController < BaseController
        include TimekeepingLocationRulesActions
      end
    end
  end
end
