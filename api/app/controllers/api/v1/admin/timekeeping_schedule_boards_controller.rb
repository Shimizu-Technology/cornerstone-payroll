# frozen_string_literal: true

module Api
  module V1
    module Admin
      class TimekeepingScheduleBoardsController < BaseController
        include RecentVerification

        rescue_from ModuleSwitch::Off, with: :render_module_switched_off
        rescue_from Timekeeping::Assignments::Error, with: :render_board_error

        prepend_before_action :mark_private_no_store
        before_action :require_module_enabled!
        before_action :forbid_impersonated_writes!, except: :show

        def show
          render json: service.board_payload(company: current_company, week_start: params[:week_start])
        end

        def create_preset
          skip_default_audit_log!
          preset = service.create_preset!(company: current_company, params: preset_params, authorize: write_authorizer)
          render json: { preset: preset }, status: :created
        end

        def update_preset
          skip_default_audit_log!
          input = request.request_parameters.slice("name", "start_time_minutes", "end_time_minutes", "crosses_midnight", "early_clock_in_minutes")
          preset = service.update_preset!(company: current_company, id: params[:id], params: input.symbolize_keys, authorize: write_authorizer)
          render json: { preset: preset }
        end

        def archive_preset
          skip_default_audit_log!
          preset = service.archive_preset!(company: current_company, id: params[:id], authorize: write_authorizer)
          render json: { preset: preset }
        end

        def create_shifts
          skip_default_audit_log!
          result = service.create_shifts!(company: current_company, params: shift_params, authorize: write_authorizer)
          render json: result, status: :created
        end

        def clear_shift
          skip_default_audit_log!
          shift = service.clear_shift!(company: current_company, id: params[:id], reason: request.request_parameters["reason"], authorize: write_authorizer)
          render json: { scheduled_shift: shift }
        end

        def clear_week
          skip_default_audit_log!
          input = request.request_parameters
          result = service.clear_week!(
            company: current_company,
            params: {
              week_start: input["week_start"],
              employee_id: input["employee_id"],
              reason: input["reason"],
              expected_count: input["expected_count"],
              expected_clearable_shift_ids: input["expected_clearable_shift_ids"]
            },
            authorize: write_authorizer
          )
          render json: result
        end

        private

        def service
          @service ||= Timekeeping::ScheduleBoard.new
        end

        def require_module_enabled!
          return if ModuleSwitch.on?(current_company, Timekeeping::Assignments::SWITCH_KEY)

          render_module_switched_off
        end

        def mark_private_no_store
          response.headers["Cache-Control"] = "private, no-store"
        end

        # View As and Clerk "Sign in as" (an "act" claim) sessions are read-only here.
        def forbid_impersonated_writes!
          return unless impersonated_session?

          render json: { code: "view_as_read_only", error: "Exit Sign in as or View As before changing schedules." }, status: :forbidden
        end

        def write_authorizer
          ->(locked_company) { revalidate_current_company_write_access!(company: locked_company) }
        end

        def preset_params
          params.permit(:name, :start_time_minutes, :end_time_minutes, :crosses_midnight, :early_clock_in_minutes)
        end

        def shift_params
          input = request.request_parameters
          {
            employee_ids: input["employee_ids"],
            work_dates: input["work_dates"],
            preset_id: input["preset_id"],
            start_time_minutes: input["start_time_minutes"],
            end_time_minutes: input["end_time_minutes"],
            crosses_midnight: input["crosses_midnight"],
            early_clock_in_minutes: input["early_clock_in_minutes"]
          }
        end

        def render_module_switched_off
          render json: { code: "module_switched_off", error: "Phone clock is switched off for this company." }, status: :not_found
        end

        def render_board_error(error)
          render json: { code: error.code, error: error.message }.merge(error.details), status: error.status
        end
      end
    end
  end
end
