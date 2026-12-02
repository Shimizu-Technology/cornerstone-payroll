# frozen_string_literal: true

module Api
  module V1
    module Admin
      class EmployeeW9Controller < BaseController
        before_action -> { require_capability!(:payroll_operations) }
        include EmployeeW9Actions

        private

        def client_audience?
          false
        end

        def revalidate_w9_write_access!
          revalidate_current_company_write_access!
        end
      end
    end
  end
end
