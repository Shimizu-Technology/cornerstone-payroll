# frozen_string_literal: true

module Api
  module V1
    module Admin
      # Reviewer-scoped Who's Working, Team Activity and the audited
      # staff-assisted entry for time a refused clock action could not record.
      class TimekeepingTeamViewsController < BaseController
        include TimekeepingTeamViewsActions

        before_action :forbid_impersonated_writes!, only: :create_staff_assisted_category_switch

        # A reviewer records the work category switch a worker missed on their
        # open shift, now or when they actually changed work (p3.02, #875).
        # Staff only, and demo-only until Phase 3 acceptance
        # (Timekeeping::ClockRules.available?).
        def create_staff_assisted_category_switch
          skip_default_audit_log!
          input = request.request_parameters
          render_result Timekeeping::StaffAssistedEntry.new(audience: timekeeping_audience).switch_work_category!(
            company: current_company,
            actor: current_user,
            employee_id: input["employee_id"],
            shift_id: input["shift_id"],
            action_key: input["action_key"],
            work_category_id: input["work_category_id"],
            switched_at: input["switched_at"],
            reason: input["reason"],
            impersonated: impersonated_session?
          )
        end
      end
    end
  end
end
