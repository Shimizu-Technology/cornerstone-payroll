# frozen_string_literal: true

module TimekeepingPeriodLocksActions
  extend ActiveSupport::Concern

  included do
    include RecentVerification

    rescue_from ModuleSwitch::Off, with: :render_module_switched_off
    rescue_from Timekeeping::ShiftReview::Error, with: :render_error

    prepend_before_action :set_no_store_cache_headers
    before_action :require_module_enabled!
    before_action :forbid_impersonated_writes!, except: :index
    before_action :require_lock_authority!, except: :index
    before_action :require_lock_step_up!, except: :index
  end

  def index
    render json: service.workspace_payload(company: current_company, actor: current_user)
  end

  def create
    skip_default_audit_log!
    input = request.request_parameters
    render_result service.lock!(
      company: current_company,
      actor: current_user,
      starts_on: input["starts_on"],
      ends_on: input["ends_on"],
      reason: input["reason"],
      action_key: input["action_key"]
    )
  end

  def unlock
    skip_default_audit_log!
    input = request.request_parameters
    render_result service.unlock!(
      company: current_company,
      actor: current_user,
      lock_id: params[:id],
      reason: input["reason"],
      action_key: input["action_key"]
    )
  end

  private

  def service
    @service ||= Timekeeping::PeriodLocks.new(audience: timekeeping_audience)
  end

  def render_result(result)
    response.headers["X-Idempotent-Replay"] = "true" if result.replayed
    render json: result.payload, status: result.status_code
  end

  def set_no_store_cache_headers
    response.headers["Cache-Control"] = "private, no-store"
  end

  # View As and Clerk "Sign in as" (an "act" claim) sessions are read-only here.
  def forbid_impersonated_writes!
    return unless impersonated_session?

    render json: { code: "impersonation_forbidden", error: "Exit Sign in as or View As before locking or unlocking time." },
      status: :forbidden
  end

  # Answered before the step-up, so nobody confirms their sign-in only to be
  # refused. The service checks it again under its locks.
  def require_lock_authority!
    return if Timekeeping::LockAuthority.allowed?(user: current_user, company: current_company, audience: timekeeping_audience)

    render json: {
      code: action_name == "unlock" ? "period_unlock_unauthorized" : "period_lock_unauthorized",
      error: Timekeeping::PeriodLocks::UNAUTHORIZED_MESSAGE
    }, status: :forbidden
  end

  def require_lock_step_up!
    require_direct_recent_verification!(impersonation_error: "Exit Sign in as or View As before locking or unlocking time.")
  end

  def require_module_enabled!
    return if ModuleSwitch.on?(current_company, Timekeeping::PhoneClock::SWITCH_KEY)

    render_module_switched_off
  end

  def render_module_switched_off
    render json: { code: "module_switched_off", error: "Phone clock is switched off for this company." }, status: :not_found
  end

  def render_error(error)
    render json: { code: error.code, error: error.message }.merge(error.details), status: error.status
  end
end
