# frozen_string_literal: true

# Shift review reads, decisions and corrections, shared by the staff review
# controller and the company-scoped supervisor controller (#874). Every
# authorization decision stays in Timekeeping::ShiftReview, which re-reads the
# actor, company assignment, review group and self-review rule on each call.
module TimekeepingReviewActions
  extend ActiveSupport::Concern

  include RecentVerification

  included do
    rescue_from ModuleSwitch::Off, with: :render_module_switched_off
    rescue_from Timekeeping::ShiftReview::Error, with: :render_review_error
    rescue_from Timekeeping::PhoneClock::Error, with: :render_clock_error

    prepend_before_action :set_no_store_cache_headers
    before_action :require_module_enabled!
    before_action :forbid_impersonated_writes!, except: %i[index show_shift batches]
  end

  def index
    render json: review_service.workspace_payload(
      company: current_company,
      actor: current_user,
      filters: index_filters
    )
  end

  def show_shift
    render json: review_service.shift_detail_payload(
      company: current_company,
      actor: current_user,
      shift_id: params[:shift_id]
    )
  end

  def bulk_decisions
    return render_view_as_forbidden if Current.view_as_grant.present?

    skip_default_audit_log!
    input = request.request_parameters
    result = review_service.bulk_decide!(
      company: current_company,
      actor: current_user,
      action_key: extract_action_key!,
      review_status: input["review_status"],
      reason: input["reason"],
      items: input["items"]
    )
    response.headers["X-Idempotent-Replay"] = "true" if result.replayed
    render json: result.payload, status: result.status_code
  end

  def batches
    render json: review_service.list_batches(
      company: current_company,
      actor: current_user
    )
  end

  def undo_batch
    return render_view_as_forbidden if Current.view_as_grant.present?

    skip_default_audit_log!
    input = request.request_parameters
    result = review_service.undo_batch!(
      company: current_company,
      actor: current_user,
      batch_id: params[:batch_id],
      action_key: extract_action_key!,
      reason: input["reason"]
    )
    response.headers["X-Idempotent-Replay"] = "true" if result.replayed
    render json: result.payload, status: result.status_code
  end

  def create_decision
    return render_view_as_forbidden if Current.view_as_grant.present?

    skip_default_audit_log!
    input = request.request_parameters
    result = review_service.decide_shift!(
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

  def create_correction
    return render_view_as_forbidden if Current.view_as_grant.present?

    skip_default_audit_log!
    input = request.request_parameters
    result = review_service.correct_shift!(
      company: current_company,
      actor: current_user,
      shift_id: params[:shift_id],
      action_key: extract_action_key!,
      corrected_clocked_in_at: input["corrected_clocked_in_at"],
      corrected_clocked_out_at: input["corrected_clocked_out_at"],
      corrected_paid_break_seconds: input["corrected_paid_break_seconds"],
      corrected_unpaid_break_seconds: input["corrected_unpaid_break_seconds"],
      unpaid_meal_intervals: input["unpaid_meal_intervals"],
      reason: input["reason"],
      expected_correction_revision: input["expected_correction_revision"],
      expected_decision_number: input["expected_decision_number"],
      expected_revision_token: input["expected_revision_token"],
      locked_period_override: input["locked_period_override"]
    )
    response.headers["X-Idempotent-Replay"] = "true" if result.replayed
    render json: result.payload, status: result.status_code
  end

  private

  def review_service
    @review_service ||= Timekeeping::ShiftReview.new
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
