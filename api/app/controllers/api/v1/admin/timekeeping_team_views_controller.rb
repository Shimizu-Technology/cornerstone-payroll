# frozen_string_literal: true

module Api
  module V1
    module Admin
      # Reviewer-scoped Who's Working, Team Activity and the audited
      # staff-assisted entry for time a refused clock action could not record.
      class TimekeepingTeamViewsController < BaseController
        rescue_from ModuleSwitch::Off, with: :render_module_switched_off
        rescue_from Timekeeping::ShiftReview::Error, with: :render_team_error

        before_action :require_module_enabled!

        def whos_working
          response.headers["Cache-Control"] = "private, no-store"
          render json: activity.whos_working_payload(company: current_company, actor: current_user)
        end

        def activity_summary
          response.headers["Cache-Control"] = "private, no-store"
          render json: activity.activity_payload(company: current_company, actor: current_user, week_start: params[:week_start])
        end

        def create_staff_assisted_entry
          response.headers["Cache-Control"] = "private, no-store"
          if Current.view_as_grant.present?
            return render json: {
              code: "review_unauthorized",
              error: "Support view sessions cannot record time for workers."
            }, status: :forbidden
          end

          skip_default_audit_log!
          input = request.request_parameters
          result = Timekeeping::StaffAssistedEntry.new.record!(
            company: current_company,
            actor: current_user,
            employee_id: input["employee_id"],
            action_key: input["action_key"],
            clocked_in_at: input["clocked_in_at"],
            clocked_out_at: input["clocked_out_at"],
            reason: input["reason"],
            recovery_source: input["recovery_source"],
            refused_clock_action_id: input["refused_clock_action_id"]
          )
          response.headers["X-Idempotent-Replay"] = "true" if result.replayed
          render json: result.payload, status: result.status_code
        end

        private

        def activity
          @activity ||= Timekeeping::TeamActivity.new
        end

        def require_module_enabled!
          return if ModuleSwitch.on?(current_company, Timekeeping::PhoneClock::SWITCH_KEY)

          render_module_switched_off
        end

        def render_module_switched_off
          render json: { code: "module_switched_off", error: "Phone clock is switched off for this company." }, status: :not_found
        end

        def render_team_error(error)
          render json: { code: error.code, error: error.message }.merge(error.details), status: error.status
        end
      end
    end
  end
end
