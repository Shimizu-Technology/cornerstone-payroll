# frozen_string_literal: true

# Workers' change requests in Shift Review (AP-6), shared by the staff,
# client and supervisor controllers. Every authorization decision (company
# access, client viewer refusal, review group scope, self-review) stays in
# Timekeeping::EmployeeEntryChanges::Review and the ShiftReview locks it
# uses; View As and Sign in as never decide.
module TimekeepingShiftChangeReviewActions
  extend ActiveSupport::Concern

  include RecentVerification

  included do
    rescue_from ModuleSwitch::Off, with: :render_change_review_switched_off
    rescue_from Timekeeping::ShiftReview::Error, with: :render_change_review_error
    rescue_from Timekeeping::HoursReport::Error, with: :render_change_review_error
    rescue_from Timekeeping::PhoneClock::Error, with: :render_change_review_error

    prepend_before_action :set_change_review_no_store
    before_action :forbid_change_review_impersonation!, only: %i[approve reject]
  end

  def index
    render json: change_review_service.list(company: current_company, actor: current_user, status: params[:status])
  end

  def approve
    skip_default_audit_log!
    input = request.request_parameters
    result = change_review_service.approve!(
      company: current_company,
      actor: current_user,
      request_id: params[:id],
      action_key: input["action_key"],
      note: input["note"],
      expected_correction_revision: input["expected_correction_revision"],
      expected_decision_number: input["expected_decision_number"],
      expected_revision_token: input["expected_revision_token"],
      export_acknowledged: input["export_acknowledged"],
      locked_period_override: input["locked_period_override"]
    )
    render_change_review_result(result)
  end

  def reject
    skip_default_audit_log!
    input = request.request_parameters
    result = change_review_service.reject!(
      company: current_company, actor: current_user, request_id: params[:id], action_key: input["action_key"], reason: input["reason"]
    )
    render_change_review_result(result)
  end

  private

  def change_review_service
    @change_review_service ||= Timekeeping::EmployeeEntryChanges::Review.new(audience: timekeeping_audience)
  end

  def render_change_review_result(result)
    response.headers["X-Idempotent-Replay"] = "true" if result.replayed
    render json: result.payload, status: result.status_code
  end

  def set_change_review_no_store
    response.headers["Cache-Control"] = "private, no-store"
  end

  def forbid_change_review_impersonation!
    if Current.view_as_grant.present?
      return render json: { code: "review_unauthorized", error: "Support view sessions cannot decide change requests." }, status: :forbidden
    end
    return unless impersonated_session?

    render json: { code: "impersonation_forbidden", error: "Exit Sign in as before deciding change requests." }, status: :forbidden
  end

  def render_change_review_switched_off
    render json: { code: "module_switched_off", error: "Phone clock is switched off for this company." }, status: :not_found
  end

  def render_change_review_error(error)
    render json: { code: error.code, error: error.message }.merge(error.details), status: error.status
  end
end
