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
          render json: with_manage_flag(
            Timekeeping::PolicySettings.payload(Timekeeping::PolicySettings.for(current_company), company: current_company)
          )
        end

        def update
          skip_default_audit_log!
          input = request.request_parameters
          render json: with_manage_flag(Timekeeping::PolicySettings.update!(
            company: current_company,
            attributes: input["settings"],
            expected_version: input["expected_version"],
            authorize: write_authorizer
          ))
        end

        # Company-defined break types (W-B): the whole list, versioned with
        # the policy.
        def break_types
          skip_default_audit_log!
          input = request.request_parameters
          Timekeeping::PolicySettings.update_break_types!(
            company: current_company,
            break_types: input["break_types"],
            expected_version: input["expected_version"],
            authorize: write_authorizer
          )
          render json: with_manage_flag(
            Timekeeping::PolicySettings.payload(Timekeeping::PolicySettings.for(current_company), company: current_company)
          )
        end

        # approved: false withdraws a recorded approval.
        def wording_approval
          skip_default_audit_log!
          input = request.request_parameters
          render json: with_manage_flag(Timekeeping::PolicySettings.record_wording_approval!(
            company: current_company,
            expected_version: input["expected_version"],
            expected_wording_revision: input["expected_wording_revision"],
            note: input["note"],
            approved: input.key?("approved") ? input["approved"] : true,
            authorize: write_authorizer
          ))
        end

        private

        def set_no_store_headers!
          response.headers["Cache-Control"] = "private, no-store"
          response.headers["Pragma"] = "no-cache"
        end

        # Recording or withdrawing the wording approval needs the same access
        # as turning a module on (manage_organization); managers can read it.
        def with_manage_flag(payload)
          can_manage = StaffRolePolicy.allowed?(current_user, :manage_organization, company: current_company)
          payload.deep_merge(
            kiosk_wording: { can_manage: can_manage },
            break_types: Timekeeping::PolicySettings.break_types_for(current_company),
            break_options: Timekeeping::BreakTypes.options(current_company).map(&:as_json),
            custom_break_types: Timekeeping::BreakTypes.custom?(current_company)
          )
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
