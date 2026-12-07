# frozen_string_literal: true

module Api
  module V1
    module Supervisor
      class RolesAccessController < BaseController
        def show
          render json: Timekeeping::RolesAccessGuide.payload(company: current_company, viewer: current_user)
        end
      end
    end
  end
end
