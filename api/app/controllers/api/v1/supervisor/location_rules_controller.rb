# frozen_string_literal: true

module Api
  module V1
    module Supervisor
      # Read-only site location rules (p3.03, #876) for the supervisor's
      # current company, so they know why a worker's clock-in was refused.
      class LocationRulesController < BaseController
        def show
          render json: Timekeeping::SiteLocationRules.new.payload(company: current_company, can_manage: false)
        end
      end
    end
  end
end
