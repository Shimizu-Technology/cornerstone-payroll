# frozen_string_literal: true

module Api
  module V1
    module Admin
      class EmployeeW4AssistedSessionsController < BaseController
        include EmployeeW4AssistedActions

        before_action -> { require_capability!(:payroll_operations) }
      end
    end
  end
end
