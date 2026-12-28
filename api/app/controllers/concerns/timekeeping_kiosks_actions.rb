# frozen_string_literal: true

module TimekeepingKiosksActions
  extend ActiveSupport::Concern

  # Typed-PIN checks, typed-PIN saves and PIN help's custom reset share the
  # per-user and per-company budgets in Timekeeping::KioskTypedPinLimiter
  # (a minute, a rolling hour and a rolling day; tighter while PIN-only PINs
  # can be under 6 digits), so no endpoint can probe past another's limit.
  TYPED_PINS_PER_USER_PER_MINUTE = Timekeeping::KioskTypedPinLimiter::NORMAL.dig("user", "minute")
  TYPED_PINS_PER_COMPANY_PER_MINUTE = Timekeeping::KioskTypedPinLimiter::NORMAL.dig("company", "minute")
  TYPED_PIN_LIMITED_ACTION = Timekeeping::KioskTypedPinLimiter::LIMITED_ACTION

  included do
    rescue_from ModuleSwitch::Off, with: :render_module_switched_off
    rescue_from Timekeeping::Kiosk::Error, with: :render_kiosk_error
    # A missing lookup key (kiosk spec 6.2) is an outage, not a server error.
    rescue_from Timekeeping::KioskLookupKey::KeyUnavailable, with: :render_kiosk_unavailable

    # Every response is no-store, including the ones that carry raw PINs.
    before_action :set_no_store_headers!
    # Listing, revocation and unlocks stay available while the switch is paused.
    before_action :require_module_enabled!,
      only: %i[create renew change_site configure_worker_credential update_settings assign_worker_pin check_worker_pin
               assign_all_worker_pins]
    before_action :limit_typed_pins!,
      only: %i[check_worker_pin assign_worker_pin assign_all_worker_pins configure_worker_credential]
    before_action :require_switch_history!,
      only: %i[index revoke disable_worker_credential unlock unlock_all lock_all unlock_worker_credential unsaved_actions
               handle_unsaved_action]
  end

  def index
    render json: service.workspace_payload(company: current_company)
  end

  def create
    skip_default_audit_log!
    input = request.request_parameters
    # Pairings use the company's configured pairing_duration_days; a per-device custom expiry is not supported.
    if input.key?("expires_in_days")
      return render json: {
        code: "unsupported_device_ttl",
        error: "Time-clock setup length is configured in company kiosk settings. Per-device expiry is not supported."
      }, status: :unprocessable_entity
    end

    result = service.create_device!(
      company: current_company,
      site_id: input["site_id"],
      name: input["name"],
      authorize: write_authorizer
    )
    render json: result, status: :created
  end

  def revoke
    skip_default_audit_log!
    input = request.request_parameters
    device = service.revoke_device!(
      company: current_company,
      device_id: params[:id],
      reason: input["reason"],
      pending_only: ActiveModel::Type::Boolean.new.cast(input["pending_only"]) == true,
      authorize: write_authorizer
    )
    render json: { device: device }
  end

  def renew
    skip_default_audit_log!
    result = service.renew_device!(company: current_company, device_id: params[:id], authorize: write_authorizer)
    render json: result
  end

  def change_site
    skip_default_audit_log!
    input = request.request_parameters
    device = service.change_device_site!(
      company: current_company,
      device_id: params[:id],
      site_id: input["site_id"],
      authorize: write_authorizer
    )
    render json: { device: device }
  end

  def configure_worker_credential
    skip_default_audit_log!
    input = request.request_parameters
    credential = service.configure_worker_credential!(
      company: current_company,
      employee_id: params[:employee_id],
      worker_code: input["worker_code"],
      pin: input["pin"],
      authorize: write_authorizer
    )
    render json: { credential: credential }
  end

  def update_settings
    skip_default_audit_log!
    input = request.request_parameters
    kwargs = {
      company: current_company,
      identification_mode: input["identification_mode"],
      break_types: input["break_types"],
      authorize: write_authorizer
    }
    kwargs[:pairing_duration_days] = input["pairing_duration_days"] if input.key?("pairing_duration_days")
    kwargs[:pin_length] = input["pin_length"] if input.key?("pin_length")
    render json: service.update_settings!(**kwargs)
  end

  # The PIN is shown once when generated; mode may be generate, custom, or worker_self_set.
  def assign_worker_pin
    skip_default_audit_log!
    input = request.request_parameters
    result = noting_typed_pin_in_use do
      service.assign_worker_pin!(
        company: current_company,
        employee_id: params[:employee_id],
        mode: input["mode"],
        pin: input["pin"],
        worker_code: input["worker_code"],
        authorize: write_authorizer
      )
    end
    render json: result
  end

  # Whether a typed PIN can be given to this worker, so the dialog can
  # say why before Save. The PIN stays in the body, out of URLs and logs.
  def check_worker_pin
    skip_default_audit_log!
    result = noting_typed_pin_in_use do
      service.check_custom_worker_pin(
        company: current_company,
        employee_id: params[:employee_id],
        pin: request.request_parameters["pin"],
        authorize: write_authorizer
      )
    end
    render json: result
  end

  def assign_all_worker_pins
    skip_default_audit_log!
    input = request.request_parameters
    result = service.assign_all_worker_pins!(
      company: current_company,
      rotate_valid: input["rotate_valid"],
      confirm: input["confirm"],
      authorize: write_authorizer
    )
    # Repairs were checked and spent before the run (limit_typed_pins!).
    # Rotated PINs are draws too: counted after, as the rotate budget
    # already limits the runs.
    typed_pin_limiter.count!("generate", result[:assigned_count] - result[:created_count]) if input["rotate_valid"] == true
    render json: result
  end

  def disable_worker_credential
    skip_default_audit_log!
    credential = service.disable_worker_credential!(
      company: current_company,
      employee_id: params[:employee_id],
      authorize: write_authorizer
    )
    render json: { credential: credential }
  end

  def unlock
    skip_default_audit_log!
    device = service.unlock_device!(company: current_company, device_id: params[:id], authorize: write_authorizer)
    render json: { device: device }
  end

  def unlock_all
    skip_default_audit_log!
    render json: service.unlock_all_devices!(company: current_company, authorize: write_authorizer)
  end

  # "Lock all time clocks": a short reason is required (AP-2).
  def lock_all
    skip_default_audit_log!
    render json: service.lock_all_devices!(
      company: current_company,
      reason: request.request_parameters["reason"],
      authorize: write_authorizer
    )
  end

  def unlock_worker_credential
    skip_default_audit_log!
    credential = service.unlock_worker_code!(
      company: current_company,
      employee_id: params[:employee_id],
      authorize: write_authorizer
    )
    render json: { credential: credential }
  end

  # Didn't save (spec 8.8): stays readable after the module is switched off.
  def unsaved_actions
    render json: service.unsaved_actions_payload(company: current_company, state: params[:state], cursor: params[:cursor])
  end

  def handle_unsaved_action
    skip_default_audit_log!
    render json: service.handle_unsaved_action!(
      company: current_company,
      intent_id: params[:id],
      note: request.request_parameters["note"],
      authorize: write_authorizer
    )
  end

  private

  def service
    @service ||= Timekeeping::Kiosk.new(audience: timekeeping_audience)
  end

  def set_no_store_headers!
    response.headers["Cache-Control"] = "private, no-store"
    response.headers["Pragma"] = "no-cache"
  end

  def require_module_enabled!
    return if ModuleSwitch.on?(current_company, Timekeeping::Kiosk::SWITCH_KEY)

    render_module_switched_off
  end

  def require_switch_history!
    return if Timekeeping::Kiosk.manageable_while_paused?(current_company)

    render_module_switched_off
  end

  def limit_typed_pins!
    # A support session's PIN change is refused (SupportSessionRefusal) and spends nothing.
    return if support_session_refusal_pending?

    kind = typed_pin_kind
    return unless kind

    requests = [ [ kind, 1 ] ]
    # Each credential a Give PINs run repairs is a generated PIN, the same
    # draw as giving one worker a PIN: checked against that budget before
    # anything is drawn, so a clear-and-repair loop stops at it.
    if kind == "bulk"
      requests << [ "generate", service.bulk_pin_repair_count(company: current_company) ]
    end
    render_typed_pin_refusal(typed_pin_limiter.spend_all!(requests))
  end

  # check and a custom PIN answer whether a typed PIN is free; a generated
  # PIN (one worker's, or a Give PINs run's) is never one in use, so many
  # draws show which are. "Let them set it" returns no PIN.
  def typed_pin_kind
    return "typed" if action_name == "check_worker_pin"
    # A manager's PIN in worker number + PIN leaves a credential with no
    # PIN-only PIN, which Give PINs then repairs with a fresh draw.
    return "generate" if action_name == "configure_worker_credential"

    if action_name == "assign_all_worker_pins"
      input = request.request_parameters
      # Every Give PINs run draws fresh PINs that are never one in use. A
      # rotation without a confirmation shaped "ROTATE <n>" is refused before
      # any draw, so only a real attempt spends.
      return "bulk" unless input["rotate_valid"] == true
      return input["confirm"].to_s.match?(/\AROTATE \d+\z/) ? "bulk_rotate" : nil
    end

    Timekeeping::KioskTypedPinLimiter.kind_for_mode(request.request_parameters["mode"])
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
      user: current_user, company: current_company, endpoint: action_name, employee_id: params[:employee_id]
    )
  end

  # Counts answers that say a typed PIN is someone's, for the "many PINs in
  # use" alert. Only typed PINs (check and custom) count.
  def noting_typed_pin_in_use
    typed = typed_pin_kind == "typed"
    result = yield
    code = result.is_a?(Hash) ? (result["code"] || result[:code]) : nil
    typed_pin_limiter.note_in_use! if typed && Timekeeping::KioskTypedPinLimiter::IN_USE_CODES.include?(code.to_s)
    result
  rescue Timekeeping::Kiosk::Error => error
    typed_pin_limiter.note_in_use! if typed && Timekeeping::KioskTypedPinLimiter::IN_USE_CODES.include?(error.code.to_s)
    raise
  end

  def write_authorizer
    ->(locked_company) { revalidate_current_company_write_access!(company: locked_company) }
  end

  def render_module_switched_off
    render json: { code: "module_switched_off", error: "Phone clock is switched off for this company." }, status: :not_found
  end

  def render_kiosk_unavailable
    render json: { error: "Time clock sign-in is temporarily unavailable", code: "kiosk_unavailable" }, status: :service_unavailable
  end

  def render_kiosk_error(error)
    render json: { code: error.code, error: error.message }.merge(error.details), status: error.status
  end
end
