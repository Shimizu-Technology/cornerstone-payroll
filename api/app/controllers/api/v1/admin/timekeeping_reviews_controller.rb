# frozen_string_literal: true

module Api
  module V1
    module Admin
      class TimekeepingReviewsController < BaseController
        include RecentVerification

        rescue_from ModuleSwitch::Off, with: :render_module_switched_off
        rescue_from Timekeeping::ShiftReview::Error, with: :render_review_error
        rescue_from Timekeeping::PhoneClock::Error, with: :render_clock_error

        prepend_before_action :set_no_store_cache_headers
        before_action :require_module_enabled!
        before_action :forbid_impersonated_writes!, only: %i[create_decision bulk_decisions create_correction attest_exception]

        def index
          render json: service.workspace_payload(
            company: current_company,
            actor: current_user,
            filters: index_filters
          )
        end

        def show_shift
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
            expected_revision_token: input["expected_revision_token"],
            locked_period_override: input["locked_period_override"]
          )
          response.headers["X-Idempotent-Replay"] = "true" if result.replayed
          render json: result.payload, status: result.status_code
        end

        # Bulk approve (or send back) selected shifts with one reason (p2.09).
        # Always 200 with an outcome per shift; a refused row names its code.
        def bulk_decisions
          return render_view_as_forbidden if Current.view_as_grant.present?

          skip_default_audit_log!
          input = request.request_parameters
          render json: service.bulk_decide!(
            company: current_company,
            actor: current_user,
            action_key: extract_action_key!,
            review_status: input["review_status"],
            reason: input["reason"],
            items: input["items"]
          )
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
            locked_period_override: input["locked_period_override"]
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

        def set_no_store_cache_headers
          response.headers["Cache-Control"] = "private, no-store"
        end

        def require_module_enabled!
          return if ModuleSwitch.on?(current_company, Timekeeping::ShiftReview::SWITCH_KEY)

          render_module_switched_off
        end

        def index_filters
          params.permit(:review_group_id, :employee_id, :status, :exceptions_only, :flag, :sort, :work_date_from, :work_date_to, :cursor)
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

        # View As keeps its own refusal; a Clerk "Sign in as" (an "act" claim)
        # session is read-only here, like locking and unlocking periods.
        def forbid_impersonated_writes!
          return unless impersonated_session?
          return render_view_as_forbidden if Current.view_as_grant.present?

          render json: { code: "impersonation_forbidden", error: "Exit Sign in as before reviewing or correcting time." },
            status: :forbidden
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
