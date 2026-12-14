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
    render json: pin_help.reset_worker_pin!(
      company: current_company,
      employee_id: params[:employee_id],
      mode: input["mode"],
      pin: input["pin"],
      scope: pin_help_scope,
      authorize: pin_help_authorizer
    )
  end

  private

  def pin_help
    @pin_help ||= Timekeeping::KioskPinHelp.new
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
