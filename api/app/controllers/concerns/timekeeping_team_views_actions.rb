# frozen_string_literal: true

module TimekeepingTeamViewsActions
  extend ActiveSupport::Concern

  included do
    include RecentVerification

    rescue_from ModuleSwitch::Off, with: :render_module_switched_off
    rescue_from Timekeeping::ShiftReview::Error, with: :render_team_error

    prepend_before_action :mark_private_no_store
    before_action :require_module_enabled!
    before_action :forbid_impersonated_writes!, only: %i[
      create_staff_assisted_entry
      create_staff_assisted_clock_in
      create_staff_assisted_clock_out
      create_staff_assisted_break_start
      create_staff_assisted_break_end
      create_staff_assisted_category_switch
    ]
  end

  def whos_working
    render json: activity.whos_working_payload(company: current_company, actor: current_user)
  end

  def activity_summary
    render json: activity.activity_payload(company: current_company, actor: current_user, week_start: params[:week_start])
  end

  def create_staff_assisted_entry
    skip_default_audit_log!
    input = request.request_parameters
    result = Timekeeping::StaffAssistedEntry.new(audience: timekeeping_audience).record!(
      company: current_company,
      actor: current_user,
      employee_id: input["employee_id"],
      action_key: input["action_key"],
      clocked_in_at: input["clocked_in_at"],
      clocked_out_at: input["clocked_out_at"],
      reason: input["reason"],
      recovery_source: input["recovery_source"],
      refused_clock_action_id: input["refused_clock_action_id"],
      site_id: input["site_id"],
      work_category_id: input["work_category_id"],
      assignment_version: input["assignment_version"],
      breaks: input["breaks"],
      impersonated: impersonated_session?
    )
    response.headers["X-Idempotent-Replay"] = "true" if result.replayed
    render json: result.payload, status: result.status_code
  end

  # A reviewer clocks a worker in, live or earlier today (p2.09).
  def create_staff_assisted_clock_in
    skip_default_audit_log!
    input = request.request_parameters
    render_result Timekeeping::StaffAssistedEntry.new(audience: timekeeping_audience).clock_in!(
      company: current_company,
      actor: current_user,
      employee_id: input["employee_id"],
      action_key: input["action_key"],
      clocked_in_at: input["clocked_in_at"],
      reason: input["reason"],
      impersonated: impersonated_session?
    )
  end

  # A reviewer clocks a worker out of their open shift, now or at the
  # corrected time they actually stopped (p2.09).
  def create_staff_assisted_clock_out
    skip_default_audit_log!
    input = request.request_parameters
    render_result Timekeeping::StaffAssistedEntry.new(audience: timekeeping_audience).clock_out!(
      company: current_company,
      actor: current_user,
      employee_id: input["employee_id"],
      shift_id: input["shift_id"],
      action_key: input["action_key"],
      clocked_out_at: input["clocked_out_at"],
      reason: input["reason"],
      impersonated: impersonated_session?
    )
  end

  # A reviewer starts a live break (rest or meal) on a worker's active shift.
  def create_staff_assisted_break_start
    skip_default_audit_log!
    input = request.request_parameters
    render_result Timekeeping::StaffAssistedEntry.new(audience: timekeeping_audience).start_break!(
      company: current_company,
      actor: current_user,
      employee_id: input["employee_id"],
      shift_id: input["shift_id"],
      action_key: input["action_key"],
      break_type: input["break_type"],
      company_break_type_id: input["company_break_type_id"],
      started_at: input["started_at"],
      reason: input["reason"],
      notes: input["notes"],
      impersonated: impersonated_session?
    )
  end

  # A reviewer ends a worker's active break on their open shift.
  def create_staff_assisted_break_end
    skip_default_audit_log!
    input = request.request_parameters
    render_result Timekeeping::StaffAssistedEntry.new(audience: timekeeping_audience).end_break!(
      company: current_company,
      actor: current_user,
      employee_id: input["employee_id"],
      shift_id: input["shift_id"],
      action_key: input["action_key"],
      ended_at: input["ended_at"],
      fully_relieved: input["fully_relieved"],
      interrupted: input["interrupted"],
      reason: input["reason"],
      impersonated: impersonated_session?
    )
  end

  # A reviewer records the work category switch a worker missed on their open
  # shift, now or when they actually changed work (p3.02, #875). Staff under
  # /admin and client portal managers under /client (AP-5), where clock rules
  # are open (Timekeeping::ClockRules.available?).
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

  private

  def render_result(result)
    response.headers["X-Idempotent-Replay"] = "true" if result.replayed
    render json: result.payload, status: result.status_code
  end

  def activity
    @activity ||= Timekeeping::TeamActivity.new(audience: timekeeping_audience)
  end

  def mark_private_no_store
    response.headers["Cache-Control"] = "private, no-store"
  end

  # View As and Clerk "Sign in as" (an "act" claim) sessions are read-only here.
  def forbid_impersonated_writes!
    return unless impersonated_session?

    render json: {
      code: "impersonation_forbidden",
      error: "Exit Sign in as or View As before recording time for workers."
    }, status: :forbidden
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
