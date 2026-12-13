# frozen_string_literal: true

module Api
  module V1
    module Admin
      # Reviewer-scoped Who's Working, Team Activity and the audited
      # staff-assisted entry for time a refused clock action could not record.
      class TimekeepingTeamViewsController < BaseController
        include TimekeepingTeamViewsActions
      end
    end
  end
end
