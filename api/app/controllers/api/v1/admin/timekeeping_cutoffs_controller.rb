# frozen_string_literal: true

module Api
  module V1
    module Admin
      # The active native timekeeping cutoff for firm staff (p3.06, #879).
      # Viewing and acknowledging follow shift review access; locking, moving
      # and resetting also need the time tracking lock capability.
      class TimekeepingCutoffsController < BaseController
        include TimekeepingCutoffManagerActions

        def change
          return render_cutoff_view_as_forbidden if Current.view_as_grant.present?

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

        def cutoff_surface
          "staff"
        end
      end
    end
  end
end
