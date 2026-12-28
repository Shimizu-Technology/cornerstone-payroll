# frozen_string_literal: true

# Kiosk PIN help (#877), shared by the staff controller and the company-scoped
# supervisor controller: the locked-number alert and worker list, an unlock,
# and a reset to a random PIN shown once. Timekeeping::KioskPinHelp decides
# who each actor may help, under the same locks as the change itself.
module KioskPinHelpActions
  extend ActiveSupport::Concern

  included do
    rescue_from ModuleSwitch::Off, with: :render_pin_help_switched_off
    rescue_from Timekeeping::Kiosk::Error, with: :render_pin_help_error
    # A missing lookup key (kiosk spec 6.2) is an outage, not a server error.
    rescue_from Timekeeping::KioskLookupKey::KeyUnavailable, with: :render_pin_help_unavailable

    # Every response is no-store, including the reset that carries a PIN. Set
    # first, so an auth or authorization refusal is uncached too.
    prepend_before_action do
      response.headers["Cache-Control"] = "private, no-store"
      response.headers["Pragma"] = "no-cache"
    end
    # A custom reset answers whether a typed PIN is free, and a generated one
    # is never a PIN in use, so both spend from the same budgets as Site
    # kiosks' check, custom PIN and generated PIN.
    before_action :limit_typed_pins!, only: :reset
  end

  def index
    render json: pin_help.help_payload(company: current_company, actor: current_user, scope: pin_help_scope)
  end

  def unlock
    skip_default_audit_log!
    render json: pin_help.unlock_worker!(
      company: current_company, employee_id: params[:employee_id], scope: pin_help_scope, authorize: pin_help_authorizer
    )
  end

  def reset
    skip_default_audit_log!
    input = request.request_parameters
    result = begin
      pin_help.reset_worker_pin!(
        company: current_company,
        employee_id: params[:employee_id],
        mode: input["mode"],
        pin: input["pin"],
        scope: pin_help_scope,
        authorize: pin_help_authorizer
      )
    rescue Timekeeping::Kiosk::Error => error
      typed_pin_limiter.note_in_use! if custom_reset? && Timekeeping::KioskTypedPinLimiter::IN_USE_CODES.include?(error.code.to_s)
      raise
    end
    render json: result
  end

  private

  def pin_help
    @pin_help ||= Timekeeping::KioskPinHelp.new
  end

  def custom_reset? = request.request_parameters["mode"].to_s.strip == "custom"

  def limit_typed_pins!
    # A support session's PIN change is refused (SupportSessionRefusal) and spends nothing.
    return if support_session_refusal_pending?

    kind = Timekeeping::KioskTypedPinLimiter.kind_for_mode(request.request_parameters["mode"])
    return unless kind

    render_typed_pin_refusal(typed_pin_limiter.spend!(kind))
  end

  # 429 when a budget is used up; 503, closed, when it can't be counted.
  def render_typed_pin_refusal(refusal)
    return unless refusal

    if refusal == Timekeeping::KioskTypedPinLimiter::UNAVAILABLE
      response.set_header("Retry-After", "60")
      return render json: { code: "pin_check_unavailable", error: "PIN changes are briefly unavailable. Try again in a minute." },
        status: :service_unavailable
    end

    response.set_header("Retry-After", refusal.retry_after.to_s)
    render json: { code: "pin_check_rate_limited", error: refusal.message }, status: :too_many_requests
  end

  def typed_pin_limiter
    @typed_pin_limiter ||= Timekeeping::KioskTypedPinLimiter.new(
      user: current_user, company: current_company, endpoint: "pin_help_reset", employee_id: params[:employee_id]
    )
  end

  def render_pin_help_switched_off
    render json: { code: "module_switched_off", error: "Phone clock is switched off for this company." }, status: :not_found
  end

  def render_pin_help_unavailable
    render json: { error: "Time clock sign-in is temporarily unavailable", code: "kiosk_unavailable" }, status: :service_unavailable
  end

  def render_pin_help_error(error)
    response.set_header("Retry-After", error.retry_after.to_s) if error.retry_after
    render json: { code: error.code, error: error.message }.merge(error.details), status: error.status
  end
end
