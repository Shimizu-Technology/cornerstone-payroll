# frozen_string_literal: true

module Api
  module V1
    module Admin
      # The active native timekeeping cutoff for firm staff (p3.06, #879).
      # Viewing and acknowledging follow shift review access; locking, moving
      # and resetting also need the time tracking lock capability.
      class TimekeepingCutoffsController < BaseController
        include TimekeepingCutoffManagerActions

        before_action :require_cutoff_manager!, only: :change

        def change
          return render_cutoff_impersonated if impersonated_session?

          skip_default_audit_log!
          input = request.request_parameters
          result = Timekeeping::CutoffControl.new(
            company: current_company,
            actor: current_user,
            pay_period_id: input["pay_period_id"],
            action: input["lock_action"],
            cutoff_at: input["cutoff_at"],
            reason: input["reason"],
            request_id: input["request_id"],
            expected_notice_version: input["expected_notice_version"]
          ).call
          response.headers["X-Idempotent-Replay"] = "true" if result.replayed
          render json: Timekeeping::CutoffManagerView.payload(company: current_company, viewer: current_user),
            status: result.replayed ? :ok : :created
        end

        private

        # Before the payload is read: someone who may not change the cutoff
        # gets a 403 whatever they sent.
        def require_cutoff_manager!
          return if Timekeeping::CutoffControl.can_manage?(user: current_user, company: current_company)

          render json: { code: "cutoff_forbidden", error: StaffRolePolicy.error_message(:manage_time_tracking_lock) }, status: :forbidden
        end

        def cutoff_surface
          "staff"
        end
      end
    end
  end
end
