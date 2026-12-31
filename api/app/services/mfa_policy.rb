# frozen_string_literal: true

class MfaPolicy
  class VerificationRequired < StandardError; end

  ERROR_MESSAGE = "Multi-factor authentication is required before accessing payroll."
  ERROR_CODE = "mfa_required"
  ENROLLMENT_REQUIRED_CODE = "mfa_enrollment_required"
  ENROLLMENT_REQUIRED_MESSAGE = "Set up two-step sign-in before accessing payroll."
  STEP_UP_MAX_AGE_MINUTES = 10
  # How far ahead of this server's clock a token's iat may be and still count
  # as just issued: Clerk's own nbf allowance (nbf = iat - 10 s).
  MAX_CLOCK_SKEW_SECONDS = 10
  ENROLLMENT_CLAIM = "two_factor_enabled"
  # Repeat denials of one session inside this window are audited once.
  DENIAL_AUDIT_WINDOW = 1.minute
  TRUTHY_VALUES = %w[1 true t yes y on].freeze

  # REQUIRE_MFA is the one switch. Off (unset or false), nobody needs a second
  # factor and step-up actions ask for a fresh password or email code instead;
  # on, every user (staff, client and employee logins alike) needs one, and
  # step-up asks for it again. Turning it on needs no code change
  # (docs/rollout/MFA_ROLLOUT_RUNBOOK.md).
  def self.enabled?(env: ENV)
    TRUTHY_VALUES.include?(env.fetch("REQUIRE_MFA", "false").to_s.strip.downcase)
  end

  # A phone sign-in login always needs one, whatever REQUIRE_MFA says: its
  # password alone never opens it (docs/EMPLOYEE_APP_PHONE_SIGN_IN.md).
  def self.required_for?(user:, env: ENV, surface: nil)
    return false unless user.present?
    return true if surface == :tax_portal
    return true if enabled?(env: env) || phone_login?(user)

    (user.respond_to?(:tax_only?) && user.tax_only?) ||
      (user.respond_to?(:tax_client?) && user.tax_client?)
  end

  def self.phone_login?(user)
    user.respond_to?(:phone_sign_in?) && user.phone_sign_in?
  end

  # The Clerk reverification level a step-up action asks for. A phone
  # sign-in login always steps up with its second factor.
  def self.step_up_level(env: ENV, user: nil)
    enabled?(env: env) || phone_login?(user) ? "second_factor" : "first_factor"
  end

  # The one step-up check (employee app switch, early access, view-as and the
  # employee portal's protected changes). With MFA on, a second factor
  # verified within the window; with it off, a first factor (password or
  # email code) re-verified through Clerk within the window.
  #
  # user: the signed-in login; a phone sign-in login always needs the second
  # factor.
  def self.recently_step_up_verified?(payload, env: ENV, max_age_minutes: STEP_UP_MAX_AGE_MINUTES, now: Time.current, user: nil)
    if enabled?(env: env) || phone_login?(user)
      recently_verified_second_factor?(payload, max_age_minutes: max_age_minutes, now: now)
    else
      recently_verified_first_factor?(payload, max_age_minutes: max_age_minutes, now: now)
    end
  end

  def self.verified_second_factor?(payload)
    second_factor_enrolled?(payload) && (factor_ages(payload)&.last || -1) >= 0
  end

  # verified_second_factor?, plus, for a phone sign-in login, the rules of
  # PhoneSecondFactor (its Clerk account's shape, Clerk's settings and the
  # company's setting). Every other login is judged exactly as before.
  def self.verified_for?(user, payload)
    return false unless verified_second_factor?(payload)
    return true unless user.respond_to?(:phone_sign_in?) && user.phone_sign_in?

    PhoneSecondFactor.verified?(user, payload)
  end

  def self.second_factor_enrolled?(payload)
    payload.is_a?(Hash) && payload[ENROLLMENT_CLAIM] == true
  end

  # The 403 body when a session lacks the second factor MFA requires: set one
  # up first (not enrolled), or sign in again and finish it (enrolled).
  # A phone login whose Clerk account no longer passes PhoneSecondFactor is
  # sent to its settings; one whose company turned phone sign-in off is sent
  # to sign in again, where the app says so.
  def self.denial_body(payload, user: nil)
    phone_unenrolled = phone_login?(user) && verified_second_factor?(payload) &&
      EmployeeLinks.phone_sign_in_on_for?(user) && !PhoneSecondFactor.verified?(user, payload)
    if second_factor_enrolled?(payload) && !phone_unenrolled
      { error: ERROR_MESSAGE, code: ERROR_CODE }
    else
      { error: ENROLLMENT_REQUIRED_MESSAGE, code: ENROLLMENT_REQUIRED_CODE }
    end
  end

  def self.recently_verified_second_factor?(payload, max_age_minutes: STEP_UP_MAX_AGE_MINUTES, now: Time.current)
    verified_second_factor?(payload) && fresh_factor?(payload, 1, max_age_minutes, now)
  end

  # fva[0]: minutes since the first factor (password, email code) was last
  # verified, which Clerk's first_factor reverification resets.
  def self.recently_verified_first_factor?(payload, max_age_minutes: STEP_UP_MAX_AGE_MINUTES, now: Time.current)
    fresh_factor?(payload, 0, max_age_minutes, now)
  end

  # How old a factor is now, in whole minutes rounded up, or nil when the
  # token can't say. fva is the age when Clerk issued the token (iat), so the
  # time since iat is added on top. Clerk floors fva to whole minutes, so a
  # factor with age n is really under n + 1 minutes old.
  def self.factor_age_minutes(payload, index, now: Time.current)
    fva = factor_ages(payload)&.fetch(index)
    return nil if fva.nil? || fva.negative?

    elapsed = token_age_seconds(payload, now)
    elapsed && fva + (elapsed / 60.0).ceil
  end

  # Accepts only an age strictly under the window, like Clerk's own
  # afterMinutes check (afterMinutes > age), so with the rounding above the
  # verification is always less than max_age_minutes old.
  def self.fresh_factor?(payload, index, max_age_minutes, now)
    return false unless max_age_minutes.is_a?(Integer) && max_age_minutes.positive?

    age = factor_age_minutes(payload, index, now: now)
    !age.nil? && age < max_age_minutes
  end
  private_class_method :fresh_factor?

  # A missing or non-integer iat can't date the verification. Clerk sets nbf
  # 10 seconds before iat to absorb clock skew, and request authentication
  # has already checked nbf, so an iat at most MAX_CLOCK_SKEW_SECONDS ahead of
  # this server's clock, with its nbf passed, means the token was just issued.
  # Any other future iat can't date it.
  def self.token_age_seconds(payload, now)
    iat = payload["iat"]
    return nil unless iat.is_a?(Integer)

    elapsed = now.to_i - iat
    return elapsed unless elapsed.negative?
    return nil if -elapsed > MAX_CLOCK_SKEW_SECONDS

    nbf = payload["nbf"]
    0 if nbf.is_a?(Integer) && nbf < iat && nbf <= now.to_i
  end
  private_class_method :token_age_seconds

  def self.factor_ages(payload)
    ages = payload["fva"] if payload.is_a?(Hash)
    ages if ages.is_a?(Array) && ages.length == 2 && ages.all? { |age| age.is_a?(Integer) && age >= -1 }
  end
  private_class_method :factor_ages

  # Records authentication#mfa_required_denied. Pass the Clerk token payload
  # so repeats collapse: the same session from the same address, refused for
  # the same reason (code) on the same surface within DENIAL_AUDIT_WINDOW, is
  # one event, not one per request or automatic retry. Without a session id, or when the cache can't
  # answer, every denial is still recorded. The request is refused either way.
  def self.record_denial!(user:, source:, subject_name:, payload: nil, request_id: nil, ip_address: nil, user_agent: nil,
    cache: Rails.cache)
    key = denial_audit_key(user, source, payload, ip_address, cache)
    return unless key.nil? || first_denial_in_window?(key, cache)

    if user.respond_to?(:tax_client?) && user.tax_client?
      record_tax_client_denial!(
        user: user, source: source, payload: payload,
        request_id: request_id, ip_address: ip_address, user_agent: user_agent
      )
      return
    end

    # Denial is an organization security event with no tenant context.
    TenantScope.as_system(reason: "Record organization MFA denial") do
      AuditLog.record!(
        user: user,
        organization_id: user.organization_id,
        company_id: nil,
        action: "authentication#mfa_required_denied",
        record_type: "users",
        record_id: user.id,
        event_category: "security",
        metadata: { source: source },
        request_id: request_id,
        subject_name: subject_name,
        ip_address: ip_address,
        user_agent: user_agent
      )
    end
  rescue ActiveRecord::ActiveRecordError, TaxAuditLog::AppendFailed => error
    AuditLogFailure.report(error, doing: "Writing an activity log entry", action: "authentication#mfa_required_denied")
    # Let the next denial try again rather than waiting out the window.
    forget_denial_audit_key(key, cache)
    Rails.logger.warn("[MFA] Could not audit authentication#mfa_required_denied for user=#{user.id} source=#{source}")
  end

  def self.record_tax_client_denial!(user:, source:, payload:, request_id:, ip_address:, user_agent:)
    code = denial_body(payload).fetch(:code)
    TaxAuditLog.append!(
      organization_id: user.organization_id,
      actor_type: "tax_client",
      actor_user_id: user.id,
      event_category: "security",
      action: "authentication#mfa_required_denied",
      outcome: "denied",
      http_status: 403,
      resource_type: "User",
      resource_id: user.id.to_s,
      reason: "Tax client requires a verified second factor",
      ip_address: ip_address,
      user_agent: user_agent,
      request_id: request_id,
      metadata: { source: source, code: code }
    )
  end
  private_class_method :record_tax_client_denial!

  # nil when repeats can't be collapsed (no session id, or no real cache), so
  # every denial is recorded. The same session from another address is a
  # separate event, so a replayed token shows up.
  def self.denial_audit_key(user, source, payload, ip_address, cache)
    sid = payload["sid"] if payload.is_a?(Hash)
    return nil unless sid.is_a?(String) && sid.present?
    return nil if cache.nil? || cache.is_a?(ActiveSupport::Cache::NullStore)

    [ "mfa_denial", user.id, source, denial_body(payload, user: user)[:code],
      Digest::SHA256.hexdigest([ sid, ip_address.to_s ].join("|")) ].join(":")
  end
  private_class_method :denial_audit_key

  # A write that returns false only means "already recorded" when the key
  # reads back: Solid Cache swallows transient database errors and returns
  # false, and those denials must still be audited.
  def self.first_denial_in_window?(key, cache)
    cache.write(key, true, unless_exist: true, expires_in: DENIAL_AUDIT_WINDOW) != false || !cache.exist?(key)
  rescue StandardError
    true
  end
  private_class_method :first_denial_in_window?

  def self.forget_denial_audit_key(key, cache)
    cache.delete(key) if key
  rescue StandardError
    nil
  end
  private_class_method :forget_denial_audit_key
end
