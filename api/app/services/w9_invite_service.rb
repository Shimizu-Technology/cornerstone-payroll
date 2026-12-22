# frozen_string_literal: true

class W9InviteService
  class Error < StandardError
    attr_reader :field, :code

    def initialize(message, field: :base, code: nil)
      super(message)
      @field = field
      @code = code
    end
  end

  class GateBlocked < Error; end
  class LockedOut < Error; end
  class Unavailable < Error; end
  class VerificationRequired < Error; end
  class AccessDenied < Error; end

  LINK_UNAVAILABLE = "This Form W-9 link can't be used. It may have expired, been replaced or already been used. " \
    "Ask the business that sent it for a new link, or give them a signed paper Form W-9."

  CreateResult = Data.define(:invite, :raw_token, :delivery_status)
  OtpVerifyResult = Data.define(:invite, :session_token)

  # on_created: called with the new invite inside the transaction that creates
  # it, before any email (a bulk send records it there). Raising rolls the
  # invite back, so nothing is emailed.
  # skip_if_open: refuse (code "w9_link_open") instead of replacing a link
  # that is still open, decided under the employee lock. A bulk send never
  # closes a newer single link.
  def self.create!(company:, employee:, actor:, recipient_email:, email_binding_confirmed:, ip_address: nil, user_agent: nil,
    on_created: nil, skip_if_open: false, &revalidate_write_access)
    Current.prevent_view_as_side_effects!
    raise ModuleSwitch::Off, "Digital W-9 is not enabled for this company" unless ModuleSwitch.on?(company, W9Digital::KEY)
    raise Error.new("Digital W-9 invites apply only to 1099 contractors.", field: :employee_id) unless employee.contractor?

    ceremony = W9CeremonyVersion.ensure_draft!
    unless ceremony.usable_for_company?(company)
      raise GateBlocked.new(
        "Electronic Form W-9 invites need approved signing wording and a recorded Guam DRT answer or in-house position. Paper Form W-9 still works.",
        code: "w9_ceremony_not_approved"
      )
    end

    confirmed = ActiveModel::Type::Boolean.new.cast(email_binding_confirmed) == true
    unless confirmed
      raise Error.new("Confirm out-of-band that this email address belongs to the contractor before sending a W-9 invite.", field: :email_binding_confirmed)
    end

    raw_token = SecureRandom.urlsafe_base64(32)
    token_digest = EmployeeW9Invite.digest_token(raw_token)
    now = Time.current
    invite = nil
    request = nil

    EmployeeW9Invite.transaction do
      company = Company.lock.find(company.id)
      employee.lock!
      actor = revalidate_write_access ? revalidate_write_access.call : lock_inviter!(company, actor)
      raise Error.new("Digital W-9 invites apply only to contractors.", field: :employee_id) unless employee.contractor?
      if employee.status == "terminated"
        raise Error.new("This contractor's record is terminated. Use a signed paper Form W-9 instead.", field: :employee_id)
      end
      if employee.w9_intake_closed?
        raise Error.new("This W-9 request was closed. Add the contractor again to send a new one.", field: :employee_id,
          code: "w9_intake_closed")
      end
      email = EmployeeLinks.normalized_email(employee.email)
      unless EmployeeLinks.email_format?(email) &&
          EmployeeLinks.same_email?(email, recipient_email)
        raise Error.new("Use the contractor's email on file. Update it in their profile before sending an invite.", field: :recipient_email)
      end
      if (blocked = EmployeeW9Invite.blocking_delivery_for(company_id: company.id, employee_id: employee.id, email: email))
        reason = blocked.delivery_status == "complained" ? "marked a previous W-9 email as spam" : "bounced a previous W-9 email"
        raise Error.new(
          "This email address #{reason}. Update the contractor's email address in their profile before sending another W-9 invite.",
          field: :recipient_email,
          code: "recipient_delivery_blocked"
        )
      end
      if skip_if_open && EmployeeW9Invite.where(company_id: company.id, employee_id: employee.id).active_pending.exists?
        raise Error.new("A W-9 link is already open for this contractor.", field: :employee_id, code: "w9_link_open")
      end
      ModuleSwitch.with_open!(company, W9Digital::KEY) do
        W9Routes.close_others!(employee: employee, reason: "reissued", actor: actor, at: now)

        invite = EmployeeW9Invite.create!(
          company: company,
          employee: employee,
          invited_by: actor,
          recipient_email: email,
          email_binding_confirmed_at: now,
          email_binding_confirmed_by: actor,
          token_digest: token_digest,
          status: "pending",
          expires_at: now + W9Digital::INVITE_LIFETIME,
          access_events: [
            {
              "event" => "invite_sent",
              "at" => now.utc.iso8601,
              "ip" => ip_address.to_s.presence,
              "user_agent" => user_agent.to_s.truncate(250).presence
            }.compact
          ]
        )

        AuditLog.record!(
          user: actor,
          company_id: company.id,
          organization_id: company.organization_id,
          action: "employee_w9#invite_created",
          record_type: "EmployeeW9Invite",
          record_id: invite.id,
          event_category: "compliance",
          ip_address: ip_address,
          user_agent: user_agent,
          metadata: {
            employee_id: employee.id,
            expires_at: invite.expires_at.utc.iso8601,
            email_binding_confirmed: true
          }
        )
        request = OnboardingFormRequests.record_w9_sent!(employee: employee, invite: invite, actor: actor, at: now)
        on_created&.call(invite)
      end
    end

    delivery_status = W9Notifications::InviteEmail.deliver_invite(invite: invite, token: raw_token)
    OnboardingFormRequests.start_deadline!(request, delivery_status: delivery_status)
    CreateResult.new(invite: invite, raw_token: raw_token, delivery_status: delivery_status)
  end

  # Trades the emailed token for a short link session. Nothing about the
  # request is returned, and no code is sent.
  def self.exchange!(invite:, token_digest:, ip_address: nil, user_agent: nil)
    session_token = SecureRandom.urlsafe_base64(32)
    on_link!(invite) do |link, _employee, now|
      next unavailable unless link.token_digest == token_digest

      link.update!(exchange_session_digest: EmployeeW9Invite.digest_token(session_token),
        exchange_session_expires_at: now + W9Digital::EXCHANGE_LIFETIME)
      link.append_access_event!(event: "link_opened", ip_address: ip_address, user_agent: user_agent, at: now)
      session_token
    end
  end

  def self.send_otp!(invite:, exchange_digest:, ip_address: nil, user_agent: nil)
    code = format("%06d", SecureRandom.random_number(1_000_000))
    sent = on_link!(invite) do |link, _employee, now|
      next unavailable unless link.usable_exchange_digest?(exchange_digest, at: now)

      if link.delivery_blocked? || EmployeeW9Invite.blocking_delivery_for(
        company_id: link.company_id, employee_id: link.employee_id, email: link.recipient_email
      )
        next Error.new(
          "This email address could not receive the W-9 email. Ask the requester to update your email address and send a new link.",
          code: "invite_delivery_blocked"
        )
      end
      if link.otp_sent_at && link.otp_sent_at > now - W9Digital::OTP_RESEND_COOLDOWN
        next LockedOut.new("Wait one minute before sending another code.", code: "otp_resend_cooldown")
      end
      if link.otp_sends_since(now - W9Digital::OTP_SEND_WINDOW) >= W9Digital::OTP_SENDS_PER_WINDOW
        next LockedOut.new("Too many codes sent. Wait 15 minutes before sending another.", code: "otp_resend_cooldown")
      end

      link.update!(
        otp_verified_at: nil,
        otp_session_digest: nil,
        w9_signing_preview: nil,
        otp_digest: EmployeeW9Invite.digest_otp(code, token_digest: link.token_digest),
        otp_sent_at: now,
        otp_expires_at: now + W9Digital::OTP_LIFETIME
      )
      link.append_access_event!(event: "otp_sent", ip_address: ip_address, user_agent: user_agent, at: now)
      link
    end

    W9Notifications::InviteEmail.deliver_otp(invite: sent, code: code)
    code
  end

  def self.verify_otp!(invite:, exchange_digest:, code:, ip_address: nil, user_agent: nil)
    cleaned = code.to_s.strip
    session_token = SecureRandom.urlsafe_base64(32)
    on_link!(invite) do |link, _employee, now|
      next unavailable unless link.usable_exchange_digest?(exchange_digest, at: now)
      unless cleaned.match?(/\A\d{6}\z/)
        next Error.new("Enter the 6-digit verification code sent to your email.", field: :code)
      end
      if link.otp_digest.blank? || link.otp_expired?(at: now)
        next Error.new("That verification code expired. Send a new 6-digit code and try again.", field: :code, code: "otp_expired")
      end

      candidate = EmployeeW9Invite.digest_otp(cleaned, token_digest: link.token_digest)
      unless ActiveSupport::SecurityUtils.secure_compare(candidate, link.otp_digest)
        link.update!(otp_attempts: link.otp_attempts + 1)
        next unavailable if link.otp_locked_out?

        next Error.new("That code isn't right. Check the newest email and try again.", field: :code, code: "otp_invalid")
      end

      link.update!(
        otp_attempts: 0,
        otp_verified_at: now,
        otp_session_digest: EmployeeW9Invite.digest_token(session_token),
        otp_digest: nil,
        otp_expires_at: nil,
        exchange_session_digest: nil,
        exchange_session_expires_at: nil
      )
      link.append_access_event!(event: "otp_verified", ip_address: ip_address, user_agent: user_agent, at: now)
      OtpVerifyResult.new(invite: link, session_token: session_token)
    end
  end

  # The reader says the link reached the wrong person. It stops for good, and
  # the people who can fix the address are told.
  def self.report_misdirected!(invite:, exchange_digest:, ip_address: nil, user_agent: nil)
    on_link!(invite) do |link, employee, now|
      next unavailable unless link.usable_exchange_digest?(exchange_digest, at: now)

      link.append_access_event!(event: "recipient_reported", ip_address: ip_address, user_agent: user_agent, at: now)
      W9Routes.close_invite!(link, employee: employee, reason: "recipient_reported", at: now)
      PortalNotifications.w9_link_reported!(link)
      link
    end
  end

  def self.record_step!(invite:, session_digest:, step:, ip_address: nil, user_agent: nil)
    on_link!(invite) do |link, _employee, now|
      refusal = session_refusal(link, session_digest, at: now)
      next refusal if refusal
      next Error.new("Choose a valid form step.", field: :step) unless W9Digital::STEP_NAMES.include?(step)

      link.append_access_event!(event: "step_viewed", step: step, ip_address: ip_address, user_agent: user_agent, at: now)
      link
    end
  end

  # Every public action on a link runs in here: company, then employee, then
  # invite (the EmployeeLinks order), with the link rechecked under those
  # locks, before any answer about what was sent. A link that no longer fits
  # its worker closes. The block returns its result, or an error to raise once
  # what it wrote has committed. Callers send mail after this returns, never
  # while the locks are held.
  def self.on_link!(invite)
    outcome = EmployeeW9Invite.transaction do
      EmployeeLinks.lock_company!(invite.company_id)
      company = Company.find(invite.company_id)
      employee = Employee.where(company_id: company.id).lock("FOR NO KEY UPDATE").find_by(id: invite.employee_id)
      next unavailable unless employee

      ModuleSwitch.with_open!(company, W9Digital::KEY) do
        link = EmployeeW9Invite.where(company_id: company.id, employee_id: employee.id).lock.find_by(id: invite.id)
        now = Time.current
        next unavailable unless link && open_link?(link, employee, at: now)

        yield link, employee, now
      end
    end
    raise outcome if outcome.is_a?(StandardError)

    outcome
  end
  private_class_method :on_link!

  # Whether a link, locked after its employee, can still be used. One whose
  # worker changed since it was sent closes with the matching reason.
  def self.open_link?(invite, employee, at: Time.current)
    return false if !invite.usable?(at: at) || invite.otp_locked_out?

    stale = if !employee.contractor? then "reclassified"
    elsif employee.status == "terminated" then "terminated"
    elsif employee.w9_intake_closed? then "cancelled"
    elsif !EmployeeLinks.same_email?(invite.recipient_email, employee.email) then "email_changed"
    end
    return true unless stale

    W9Routes.close_invite!(invite, employee: employee, reason: stale, at: at)
    false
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

  def self.lock_inviter!(company, user)
    actor = User.lock.find_by(id: user&.id)
    company.company_assignments.where(user_id: actor&.id).lock.load
    return actor if inviter_allowed?(actor, company)

    raise AccessDenied, "You do not have permission to send Form W-9 invites."
  end
  private_class_method :lock_inviter!

  # Who may send a Form W-9 invite: a client manager of the company, or staff
  # with payroll operations. Never a client viewer.
  def self.inviter_allowed?(actor, company)
    return false unless actor.is_a?(User) && actor.payroll_access_allowed? && actor.can_access_company?(company.id)

    actor.client? ? !actor.client_viewer? : StaffRolePolicy.allowed?(actor, :payroll_operations, company: company)
  end
end
