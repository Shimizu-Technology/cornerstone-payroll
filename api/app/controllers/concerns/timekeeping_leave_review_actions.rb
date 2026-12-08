# frozen_string_literal: true

# Leave request review (#878), shared by the staff controller and the
# company-scoped supervisor controller. Every authorization decision (company
# access, review group, self-review) stays in Timekeeping::LeaveRequests,
# which re-reads the actor under lock on each write. Both Clerk "Sign in as"
# and support View As sessions are read-only here.
module TimekeepingLeaveReviewActions
  extend ActiveSupport::Concern
  include RecentVerification

  included do
    rescue_from ModuleSwitch::Off, with: :render_leave_module_switched_off
    rescue_from Timekeeping::Assignments::Error, with: :render_leave_error

    before_action :require_leave_module_enabled!
    before_action :forbid_impersonated_leave_writes!, except: :index
  end

  def index
    response.headers["Cache-Control"] = "private, no-store"
    render json: leave_service.review_payload(
      company: current_company,
      actor: current_user,
      filters: { status: params[:status], employee_id: params[:employee_id] },
      controller_path: controller_path
    )
  end

  def approve
    skip_default_audit_log!
    input = request.request_parameters
    render json: leave_service.approve!(
      company: current_company, actor: current_user, id: params[:id],
      expected_version: input["expected_version"], reason: input["reason"],
      resolve_conflicting_shift_ids: input["resolve_conflicting_shift_ids"], controller_path: controller_path
    )
  end

  def decline
    skip_default_audit_log!
    input = request.request_parameters
    render json: leave_service.decline!(
      company: current_company, actor: current_user, id: params[:id],
      expected_version: input["expected_version"], reason: input["reason"], controller_path: controller_path
    )
  end

  def undo_decision
    skip_default_audit_log!
    render json: leave_service.undo_decision!(
      company: current_company, actor: current_user, id: params[:id],
      expected_version: request.request_parameters["expected_version"], controller_path: controller_path
    )
  end

  def change_decision
    skip_default_audit_log!
    input = request.request_parameters
    render json: leave_service.change_decision!(
      company: current_company, actor: current_user, id: params[:id],
      expected_version: input["expected_version"], to_status: input["to_status"], reason: input["reason"],
      resolve_conflicting_shift_ids: input["resolve_conflicting_shift_ids"], controller_path: controller_path
    )
  end

  private

  def leave_service
    @leave_service ||= Timekeeping::LeaveRequests.new
  end

  def require_leave_module_enabled!
    return if ModuleSwitch.on?(current_company, Timekeeping::LeaveRequests::SWITCH_KEY)

    render_leave_module_switched_off
  end

  def forbid_impersonated_leave_writes!
    return unless impersonated_session?

    render json: { code: "view_as_read_only", error: "Exit Sign in as or View As before deciding leave requests." }, status: :forbidden
  end

  def render_leave_module_switched_off
    render json: { code: "module_switched_off", error: "Phone clock is switched off for this company." }, status: :not_found
  end

  def render_leave_error(error)
    render json: { code: error.code, error: error.message }.merge(error.details), status: error.status
  end
end
