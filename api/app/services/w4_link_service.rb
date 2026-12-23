# frozen_string_literal: true

# The login-free W-4 link (docs/design/LOGIN_FREE_W4_LINK_2026-12-22.md), the
# W-2 employee's twin of W9InviteService: a one-time emailed link, traded for
# a short link session, which sends a 6-digit code to the email on file; the
# code opens the session that fills in and signs (W4LinkSigning).
#
# Raw tokens, link sessions, codes and signing sessions are returned to the
# caller once and never stored, logged or audited: only their digests are.
class W4LinkService
  class Error < StandardError
    attr_reader :field, :code

    def initialize(message, field: :base, code: nil)
      super(message)
      @field = field
      @code = code
    end
  end

  class LockedOut < Error; end
  class Unavailable < Error; end
  class VerificationRequired < Error; end

  KEY = W4PaperEntryService::KEY
  LINK_UNAVAILABLE = "This Form W-4 link can't be used. It may have expired, been replaced or already been used. " \
    "Ask your employer for a new link, or give them a signed paper Form W-4."

  OtpVerifyResult = Data.define(:invite, :session_token)

  # Called under the company → employee lock (OnboardingForms::W4Invite),
  # after the worker was checked. Closes any older link first, so a worker
  # never has two. Returns [invite, raw_token]; the caller emails the token
  # after its transaction commits.
  def self.issue!(employee:, actor:, at: Time.current)
    email = EmployeeLinks.normalized_email(employee.email)
    raise Error.new("Add the employee's email first.", field: :email) unless EmployeeLinks.email_format?(email)

    W4Routes.close_others!(employee: employee, reason: "reissued", actor: actor, at: at)
    raw_token = SecureRandom.urlsafe_base64(32)
    invite = EmployeeW4Invite.create!(
      company_id: employee.company_id, employee: employee, invited_by: actor, recipient_email: email,
      token_digest: EmployeeW4Invite.digest_token(raw_token), status: "pending", expires_at: at + W4LinkRules::INVITE_LIFETIME,
      access_events: [ { "event" => "invite_sent", "at" => at.utc.iso8601 } ]
    )
    AuditLog.record!(
      user: actor, company_id: employee.company_id, organization_id: employee.company.organization_id,
      action: "employee_w4#link_created", record_type: "EmployeeW4Invite", record_id: invite.id,
      subject_name: employee.display_name, event_category: "compliance",
      metadata: { employee_id: employee.id, expires_at: invite.expires_at.utc.iso8601 }
    )
    [ invite, raw_token ]
  end

  # Trades the emailed token for a short link session. Nothing about the
  # request is returned, and no code is sent.
  def self.exchange!(invite:, token_digest:, ip_address: nil, user_agent: nil)
    session_token = SecureRandom.urlsafe_base64(32)
    on_link!(invite) do |link, _employee, now|
      next unavailable unless link.token_digest?(token_digest)

      link.update!(exchange_session_digest: EmployeeW4Invite.digest_token(session_token),
        exchange_session_expires_at: now + W4LinkRules::EXCHANGE_LIFETIME)
      link.append_access_event!(event: "link_opened", ip_address: ip_address, user_agent: user_agent, at: now)
      session_token
    end
  end

  def self.send_otp!(invite:, exchange_digest:, ip_address: nil, user_agent: nil)
    code = format("%06d", SecureRandom.random_number(1_000_000))
    sent = on_link!(invite) do |link, _employee, now|
      next unavailable unless link.usable_exchange_digest?(exchange_digest, at: now)

      # This link's own bounce, or another W-4 link's to the same address.
      blocked = link.delivery_blocked? ||
        EmployeeW4Invite.blocking_delivery_for(company_id: link.company_id, employee_id: link.employee_id, email: link.recipient_email)
      if blocked
        next Error.new("This email address could not receive the W-4 email. Ask your employer to update your email address and send a new link.",
          code: "invite_delivery_blocked")
      end
      if link.otp_sent_at && link.otp_sent_at > now - W4LinkRules::OTP_RESEND_COOLDOWN
        next LockedOut.new("Wait one minute before sending another code.", code: "otp_resend_cooldown")
      end
      if link.otp_sends_since(now - W4LinkRules::OTP_SEND_WINDOW) >= W4LinkRules::OTP_SENDS_PER_WINDOW
        next LockedOut.new("Too many codes sent. Wait 15 minutes before sending another.", code: "otp_resend_cooldown")
      end

      link.update!(
        otp_verified_at: nil, otp_session_digest: nil,
        otp_digest: EmployeeW4Invite.digest_otp(code, token_digest: link.token_digest),
        otp_sent_at: now, otp_expires_at: now + W4LinkRules::OTP_LIFETIME
      )
      link.append_access_event!(event: "otp_sent", ip_address: ip_address, user_agent: user_agent, at: now)
      link
    end

    status = W4LinkEmail.deliver_otp(invite: sent, code: code)
    return code unless %i[failed skipped].include?(status)

    # The code never went out: it can't be used, and the cooldown doesn't
    # hold the worker back from asking again. The send still counts toward
    # the 15-minute limit (its otp_sent event stays).
    release_unsent_code!(invite, sent_at: sent.otp_sent_at)
    raise Error.new("We couldn't send your verification code. Try again in a moment.", code: "otp_delivery_failed")
  end

  def self.release_unsent_code!(invite, sent_at:)
    on_link!(invite) do |link, _employee, _now|
      # Not if a newer code was sent meanwhile (stored to the microsecond).
      next unless link.otp_sent_at && (link.otp_sent_at - sent_at).abs < 0.001

      link.update!(otp_digest: nil, otp_expires_at: nil, otp_sent_at: nil)
      nil
    end
  end

  def self.verify_otp!(invite:, exchange_digest:, code:, ip_address: nil, user_agent: nil)
    cleaned = code.to_s.strip
    session_token = SecureRandom.urlsafe_base64(32)
    on_link!(invite) do |link, _employee, now|
      next unavailable unless link.usable_exchange_digest?(exchange_digest, at: now)
      next Error.new("Enter the 6-digit verification code sent to your email.", field: :code) unless cleaned.match?(/\A\d{6}\z/)
      if link.otp_digest.blank? || link.otp_expired?(at: now)
        next Error.new("That verification code expired. Send a new 6-digit code and try again.", field: :code, code: "otp_expired")
      end

      candidate = EmployeeW4Invite.digest_otp(cleaned, token_digest: link.token_digest)
      unless ActiveSupport::SecurityUtils.secure_compare(candidate, link.otp_digest)
        link.update!(otp_attempts: link.otp_attempts + 1)
        next unavailable if link.otp_locked_out?

        next Error.new("That code isn't right. Check the newest email and try again.", field: :code, code: "otp_invalid")
      end

      link.update!(
        otp_attempts: 0, otp_verified_at: now, otp_session_digest: EmployeeW4Invite.digest_token(session_token),
        otp_digest: nil, otp_expires_at: nil, exchange_session_digest: nil, exchange_session_expires_at: nil
      )
      link.append_access_event!(event: "otp_verified", ip_address: ip_address, user_agent: user_agent, at: now)
      OtpVerifyResult.new(invite: link, session_token: session_token)
    end
  end

  # The reader says the link reached the wrong person. It stops for good.
  def self.report_misdirected!(invite:, exchange_digest:, ip_address: nil, user_agent: nil)
    on_link!(invite) do |link, employee, now|
      next unavailable unless link.usable_exchange_digest?(exchange_digest, at: now)

      link.append_access_event!(event: "recipient_reported", ip_address: ip_address, user_agent: user_agent, at: now)
      W4Routes.close_invite!(link, employee: employee, reason: "recipient_reported", at: now)
      PortalNotifications.w4_link_reported!(link)
      link
    end
  end

  # Every public action on a link runs in here: company, then employee, then
  # link (the EmployeeLinks order), with the link rechecked under those
  # locks, before any answer about what was sent. A link that no longer fits
  # its worker closes. The block returns its result, or an error to raise
  # once what it wrote has committed. Callers send mail after this returns.
  def self.on_link!(invite)
    outcome = EmployeeW4Invite.transaction do
      EmployeeLinks.lock_company!(invite.company_id)
      company = Company.find(invite.company_id)
      employee = Employee.where(company_id: company.id).lock("FOR NO KEY UPDATE").find_by(id: invite.employee_id)
      next unavailable unless employee
      next unavailable unless link_open_for?(company)

      ModuleSwitch.with_open!(company, KEY) do
        link = EmployeeW4Invite.where(company_id: company.id, employee_id: employee.id).lock.find_by(id: invite.id)
        now = Time.current
        next unavailable unless link && open_link?(link, employee, at: now)

        yield link, employee, now
      end
    end
    raise outcome if outcome.is_a?(StandardError)

    outcome
  end

  # Whether this company can take a W-4 on a link now: Digital W-4 on and
  # the link gates passing. Links already sent keep working when the
  # company's link choice is turned off; only new sends follow it.
  def self.link_open_for?(company)
    ModuleSwitch.on?(company, KEY) && W4GoLiveGates.for(company).ready?(W4GoLiveGates::EMAIL_LINK)
  end

  # Closes a link whose worker changed since it was sent, in its own
  # transaction, so the close stays when the caller then refuses and rolls
  # back (W4LinkSigning#verify_signer!). on_link! commits open_link?'s close
  # before it raises the uniform answer.
  def self.close_stale!(invite)
    on_link!(invite) { nil }
  rescue Unavailable
    nil
  end

  # Whether a link, locked after its employee, can still be used. One whose
  # worker changed since it was sent closes with the matching reason.
  def self.open_link?(invite, employee, at: Time.current)
    return false if !invite.usable?(at: at) || invite.otp_locked_out?

    reason = stale_reason(invite, employee)
    return true unless reason

    W4Routes.close_invite!(invite, employee: employee, reason: reason, at: at)
    false
  end

  def self.stale_reason(invite, employee)
    today = PayrollBusinessClock.today
    if !employee.w2_employee? then "reclassified"
    elsif employee.status == "terminated" || (employee.termination_date && employee.termination_date <= today) then "terminated"
    elsif employee.status != "active" then "deactivated"
    elsif !EmployeeLinks.same_email?(invite.recipient_email, employee.email) then "email_changed"
    elsif OnboardingForms::W4Delivery.app_user?(employee) then "app_route"
    end
  end

  # A lapsed session can verify again. Anything else gets the one answer every
  # unusable link gets, so it never says whether a link exists or why it ended.
  def self.session_refusal(invite, session_digest, at: Time.current)
    return unavailable unless invite.session_digest?(session_digest)
    return if invite.usable_session_digest?(session_digest, at: at)

    VerificationRequired.new("Verify your email with a new code before continuing.", code: "otp_verification_required")
  end

  def self.unavailable
    Unavailable.new(LINK_UNAVAILABLE, code: "link_unavailable")
  end
end
