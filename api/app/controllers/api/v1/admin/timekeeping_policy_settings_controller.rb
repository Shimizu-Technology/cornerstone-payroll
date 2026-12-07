# frozen_string_literal: true

module Api
  module V1
    module Admin
      # A company's timekeeping policy (p1.08 B5). Readable and editable while
      # the phone clock is off, so staff can set the policy and record the
      # client's wording approval before switch-on.
      class TimekeepingPolicySettingsController < BaseController
        rescue_from Timekeeping::PolicySettings::Error, with: :render_policy_error

        before_action :set_no_store_headers!

        def show
          render json: Timekeeping::PolicySettings.payload(Timekeeping::PolicySettings.for(current_company), company: current_company)
        end

        def update
          skip_default_audit_log!
          input = request.request_parameters
          render json: Timekeeping::PolicySettings.update!(
            company: current_company,
            attributes: input["settings"],
            expected_version: input["expected_version"],
            authorize: write_authorizer
          )
        end

        # approved: false withdraws a recorded approval.
        def wording_approval
          skip_default_audit_log!
          input = request.request_parameters
          render json: Timekeeping::PolicySettings.record_wording_approval!(
            company: current_company,
            expected_version: input["expected_version"],
            note: input["note"],
            approved: input.key?("approved") ? input["approved"] : true,
            authorize: write_authorizer
          )
        end

        private

        def set_no_store_headers!
          response.headers["Cache-Control"] = "private, no-store"
          response.headers["Pragma"] = "no-cache"
        end

        def write_authorizer
          ->(locked_company) { revalidate_current_company_write_access!(company: locked_company) }
        end

        def render_policy_error(error)
          render json: { code: error.code, error: error.message }.merge(error.details), status: error.status
        end
      end
    end
  end
end
