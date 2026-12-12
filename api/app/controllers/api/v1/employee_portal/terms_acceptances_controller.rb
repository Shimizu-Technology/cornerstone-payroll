# frozen_string_literal: true

module Api
  module V1
    module EmployeePortal
      # A signed-in employee agrees to the Employee App Terms and Privacy
      # Notice now in effect (EmployeeTermsAcceptance). Never in a support
      # view: only the employee can agree.
      class TermsAcceptancesController < BaseController
        include RecentVerification

        skip_before_action :require_current_terms_acceptance!

        # POST /api/v1/employee/terms_acceptance
        def create
          return head :not_found if impersonated_session? || @employee_link.nil? || @employee_link.user_id != @current_user.id

          result = EmployeeTermsAcceptance.accept!(@employee_link, user: @current_user,
            version: params[:terms_version], request: request)
          if result == :terms_updated
            return render json: { error: "The terms were updated. Please review them again.", code: "terms_updated" },
              status: :conflict
          end

          # EmployeeLinks.audit! recorded the acceptance itself.
          skip_default_audit_log!
          render json: { terms: EmployeeTermsAcceptance.status(@employee_link) }
        end
      end
    end
  end
end
