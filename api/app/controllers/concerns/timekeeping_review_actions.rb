# frozen_string_literal: true

# Shift review reads, decisions and corrections, shared by the staff review
# controller and the company-scoped supervisor controller (#874). Every
# authorization decision stays in Timekeeping::ShiftReview, which re-reads the
# actor, company assignment, review group and self-review rule on each call.
module TimekeepingReviewActions
  extend ActiveSupport::Concern

  included do
    rescue_from ModuleSwitch::Off, with: :render_module_switched_off
    rescue_from Timekeeping::ShiftReview::Error, with: :render_review_error
    rescue_from Timekeeping::HoursReport::Error, with: :render_review_error
    rescue_from Timekeeping::PhoneClock::Error, with: :render_clock_error

    before_action :require_module_enabled!
  end

  def index
    response.headers["Cache-Control"] = "private, no-store"
    render json: with_short_lunches(review_service.workspace_payload(
      company: current_company,
      actor: current_user,
      filters: index_filters
    ))
  end

  def show_shift
    response.headers["Cache-Control"] = "private, no-store"
    render json: with_short_lunches(review_service.shift_detail_payload(
      company: current_company,
      actor: current_user,
      shift_id: params[:shift_id]
    ))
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
    render json: with_short_lunches(result.payload), status: result.status_code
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
      worked_meal_break_ids: input["worked_meal_break_ids"],
      kept_paid_break_ids: input["kept_paid_break_ids"],
      export_acknowledged: input["export_acknowledged"],
      reason: input["reason"],
      expected_correction_revision: input["expected_correction_revision"],
      expected_decision_number: input["expected_decision_number"],
      expected_revision_token: input["expected_revision_token"],
      locked_period_override: input["locked_period_override"]
    )
    response.headers["X-Idempotent-Replay"] = "true" if result.replayed
    render json: with_short_lunches(result.payload), status: result.status_code
  end

  # "Mark lunch paid (worked)" (W-B): one tap that corrects the shift so one
  # unpaid lunch counts as worked time, through the normal correction path.
  def mark_lunch_paid
    return render_view_as_forbidden if Current.view_as_grant.present?

    skip_default_audit_log!
    input = request.request_parameters
    result = review_service.mark_lunch_paid!(
      company: current_company,
      actor: current_user,
      shift_id: params[:shift_id],
      break_id: input["break_id"],
      action_key: extract_action_key!,
      reason: input["reason"],
      expected_correction_revision: input["expected_correction_revision"],
      expected_decision_number: input["expected_decision_number"],
      expected_revision_token: input["expected_revision_token"],
      export_acknowledged: input["export_acknowledged"],
      locked_period_override: input["locked_period_override"]
    )
    response.headers["X-Idempotent-Replay"] = "true" if result.replayed
    render json: with_short_lunches(result.payload), status: result.status_code
  end

  private

  # Adds each shift's short-lunch note (Timekeeping::ShortLunch) to a review
  # payload, after ShiftReview has built and authorized it: only shifts the
  # reviewer can already see are in it, and the note never enters the
  # payload's revision tokens or fingerprints. Every shift row gets
  # short_lunches, empty when nothing is flagged.
  def with_short_lunches(payload)
    return payload unless payload.is_a?(Hash)

    rows = Array(payload["shifts"]).grep(Hash)
    rows << payload["shift"] if payload["shift"].is_a?(Hash)
    rows = rows.select { |row| row["id"].present? }
    return payload if rows.empty?

    shifts = TimekeepingShift.where(company_id: current_company.id, id: rows.map { |row| row["id"] }.uniq)
      .includes(:breaks, :corrections, :shift_exceptions).to_a
    lunches = Timekeeping::ShortLunch.by_shift_id(shifts)
    rows.each { |row| row["short_lunches"] = lunches.fetch(row["id"].to_i, []) }
    payload
  end

  def review_service
    @review_service ||= Timekeeping::ShiftReview.new(audience: timekeeping_audience)
  end

  def require_module_enabled!
    return if ModuleSwitch.on?(current_company, Timekeeping::ShiftReview::SWITCH_KEY)

    render_module_switched_off
  end

  def index_filters
    params.permit(:review_group_id, :employee_id, :status, :exceptions_only, :needs_attention, :flag, :sort, :work_date_from, :work_date_to, :cursor)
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

  # Review batches off while Phone clock stays on gets its own code, so the client keeps its
  # action key for a retry; Phone clock itself off stays module_switched_off.
  def render_module_switched_off(error = nil)
    if error.is_a?(Timekeeping::ShiftReview::ReviewBatchesOff) &&
        ModuleSwitch.on?(current_company, Timekeeping::ShiftReview::SWITCH_KEY)
      render json: { code: "review_batches_switched_off", error: error.message }, status: :not_found
    else
      render json: { code: "module_switched_off", error: "Phone clock is switched off for this company." }, status: :not_found
    end
  end

  def render_review_error(error)
    render json: { code: error.code, error: error.message }.merge(error.details), status: error.status
  end

  def render_clock_error(error)
    render json: { code: error.code, error: error.message }.merge(error.details), status: error.status
  end
end
