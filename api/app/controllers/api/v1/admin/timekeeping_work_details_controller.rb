# frozen_string_literal: true

module Api
  module V1
    module Admin
      # Required work details for practice time (p2.03): the required-from
      # date and task setting, Unassigned time and its authorized correction,
      # and review of Log my day submissions.
      class TimekeepingWorkDetailsController < BaseController
        rescue_from ModuleSwitch::Off, with: :render_module_switched_off
        rescue_from Timekeeping::WorkLines::Error, with: :render_error
        rescue_from Timekeeping::ShiftReview::Error, with: :render_error
        rescue_from Timekeeping::PhoneClock::Error, with: :render_error

        before_action :require_module_enabled!
        before_action :refuse_view_as!, except: :index

        def index
          response.headers["Cache-Control"] = "private, no-store"
          render json: service.workspace_payload(company: current_company, actor: current_user, filters: params.permit(:from, :to))
        end

        def update_settings
          skip_default_audit_log!
          input = request.request_parameters
          render json: service.update_settings!(
            company: current_company, actor: current_user, required_from: input["required_from"],
            task_required: input["task_required"], expected_version: input["expected_version"]
          )
        end

        def correct_shift
          input = request.request_parameters
          render_result service.correct_shift!(
            company: current_company, actor: current_user, shift_id: params[:shift_id], lines: input["lines"],
            reason: input["reason"], action_key: extract_action_key!, expected_version: input["expected_version"]
          )
        end

        def correct_day_log
          input = request.request_parameters
          render_result service.correct_day_log!(
            company: current_company, actor: current_user, work_log_id: params[:id], lines: input["lines"],
            reason: input["reason"], action_key: extract_action_key!, expected_version: input["expected_version"]
          )
        end

        def approve_day_log
          render_result service.approve_day_log!(
            company: current_company, actor: current_user, work_log_id: params[:id],
            expected_version: request.request_parameters["expected_version"]
          )
        end

        private

        def service
          @service ||= Timekeeping::WorkLines::Review.new
        end

        def render_result(result)
          skip_default_audit_log!
          response.headers["X-Idempotent-Replay"] = "true" if result.replayed
          render json: result.payload, status: result.status_code
        end

        def require_module_enabled!
          return if ModuleSwitch.on?(current_company, Timekeeping::PhoneClock::SWITCH_KEY)

          render_module_switched_off
        end

        def refuse_view_as!
          return unless Current.view_as_grant.present?

          render json: { code: "review_unauthorized", error: "Support view sessions cannot change work details." }, status: :forbidden
        end

        def extract_action_key!
          header_key = request.headers["Idempotency-Key"]
          body_key = request.request_parameters["action_key"]
          header_value = header_key.is_a?(String) ? header_key.strip : ""
          body_value = body_key.is_a?(String) ? body_key.strip : ""
          if header_value.present? && body_value.present? && header_value != body_value
            raise Timekeeping::WorkLines::ValidationError.new("invalid_action_key", "Idempotency-Key header and action_key body must match.")
          end

          body_value.presence || header_value
        end

        def render_module_switched_off
          render json: { code: "module_switched_off", error: "Phone clock is switched off for this company." }, status: :not_found
        end

        def render_error(error)
          render json: { code: error.code, error: error.message }.merge(error.details), status: error.status
        end
      end
    end
  end
end
