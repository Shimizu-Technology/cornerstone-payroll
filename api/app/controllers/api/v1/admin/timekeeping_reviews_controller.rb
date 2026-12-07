# frozen_string_literal: true

module Api
  module V1
    module Admin
      class TimekeepingReviewsController < BaseController
        rescue_from ModuleSwitch::Off, with: :render_module_switched_off
        rescue_from Timekeeping::ShiftReview::Error, with: :render_review_error
        rescue_from Timekeeping::HoursReport::Error, with: :render_review_error
        rescue_from Timekeeping::PhoneClock::Error, with: :render_clock_error

        before_action :require_module_enabled!

        def index
          response.headers["Cache-Control"] = "private, no-store"
          render json: service.workspace_payload(
            company: current_company,
            actor: current_user,
            filters: index_filters
          )
        end

        def show_shift
          response.headers["Cache-Control"] = "private, no-store"
          render json: service.shift_detail_payload(
            company: current_company,
            actor: current_user,
            shift_id: params[:shift_id]
          )
        end

        def create_decision
          return render_view_as_forbidden if Current.view_as_grant.present?

          skip_default_audit_log!
          input = request.request_parameters
          result = service.decide_shift!(
            company: current_company,
            actor: current_user,
            shift_id: params[:shift_id],
            action_key: extract_action_key!,
            review_status: input["review_status"],
            overtime_authorization_status: input["overtime_authorization_status"],
            reason: input["reason"],
            expected_correction_revision: input["expected_correction_revision"],
            expected_decision_number: input["expected_decision_number"],
            expected_revision_token: input["expected_revision_token"]
          )
          response.headers["X-Idempotent-Replay"] = "true" if result.replayed
          render json: result.payload, status: result.status_code
        end

        def create_correction
          return render_view_as_forbidden if Current.view_as_grant.present?

          skip_default_audit_log!
          input = request.request_parameters
          result = service.correct_shift!(
            company: current_company,
            actor: current_user,
            shift_id: params[:shift_id],
            action_key: extract_action_key!,
            corrected_clocked_in_at: input["corrected_clocked_in_at"],
            corrected_clocked_out_at: input["corrected_clocked_out_at"],
            corrected_paid_break_seconds: input["corrected_paid_break_seconds"],
            corrected_unpaid_break_seconds: input["corrected_unpaid_break_seconds"],
            reason: input["reason"],
            expected_correction_revision: input["expected_correction_revision"],
            expected_decision_number: input["expected_decision_number"],
            expected_revision_token: input["expected_revision_token"],
            export_acknowledged: input["export_acknowledged"] == true
          )
          response.headers["X-Idempotent-Replay"] = "true" if result.replayed
          render json: result.payload, status: result.status_code
        end

        def attest_exception
          return render_view_as_forbidden if Current.view_as_grant.present?

          skip_default_audit_log!
          input = request.request_parameters
          result = service.attest_exception!(
            company: current_company,
            actor: current_user,
            shift_id: params[:shift_id],
            exception_type: input["exception_type"],
            action_key: extract_action_key!,
            reason: input["reason"],
            evidence_summary: input["evidence_summary"],
            work_date: input["work_date"],
            related_shift_id: input["related_shift_id"],
            expected_revision_token: input["expected_revision_token"]
          )
          response.headers["X-Idempotent-Replay"] = "true" if result.replayed
          render json: result.payload, status: result.status_code
        end

        private

        def service
          @service ||= Timekeeping::ShiftReview.new
        end

        def require_module_enabled!
          return if ModuleSwitch.on?(current_company, Timekeeping::ShiftReview::SWITCH_KEY)

          render_module_switched_off
        end

        def index_filters
          params.permit(:review_group_id, :employee_id, :status, :exceptions_only, :work_date_from, :work_date_to, :cursor)
        end

        def extract_action_key!
          header_key = request.headers["Idempotency-Key"]
          body_key = request.request_parameters["action_key"]

          header_value = header_key.is_a?(String) ? header_key.strip : ""
          body_value = body_key.is_a?(String) ? body_key.strip : ""

          if header_value.present? && body_value.present? && header_value != body_value
            raise Timekeeping::ShiftReview::ValidationError.new(
              "invalid_action_key",
              "Idempotency-Key header and action_key body must match."
            )
          end

          body_value.presence || header_value
        end

        def render_view_as_forbidden
          render json: {
            code: "review_unauthorized",
            error: "Support view sessions cannot review or correct timekeeping shifts."
          }, status: :forbidden
        end

        def render_module_switched_off
          render json: { code: "module_switched_off", error: "Phone clock is switched off for this company." }, status: :not_found
        end

        def render_review_error(error)
          render json: { code: error.code, error: error.message }.merge(error.details), status: error.status
        end

        def render_clock_error(error)
          render json: { code: error.code, error: error.message }.merge(error.details), status: error.status
        end
      end
    end
  end
end
