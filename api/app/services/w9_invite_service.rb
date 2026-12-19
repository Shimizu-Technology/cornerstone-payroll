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
  class Expired < Error; end
  class VerificationRequired < Error; end
  class AccessDenied < Error; end

  CreateResult = Data.define(:invite, :raw_token, :delivery_status)
  OtpVerifyResult = Data.define(:invite, :session_token)

  def self.create!(company:, employee:, actor:, recipient_email:, email_binding_confirmed:, ip_address: nil, user_agent: nil, &revalidate_write_access)
    Current.prevent_view_as_side_effects!
    raise ModuleSwitch::Off, "Digital W-9 is not enabled for this company" unless ModuleSwitch.on?(company, W9Digital::KEY)
    raise Error.new("Digital W-9 invites apply only to 1099 contractors.", field: :employee_id) unless employee.contractor?

    ceremony = W9CeremonyVersion.ensure_draft!
    unless ceremony.usable_for_company?(company)
      raise GateBlocked.new(
        "Electronic Form W-9 signing requires counsel-approved ceremony wording and recorded Guam DRT confirmation before inviting real contractors.",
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

    EmployeeW9Invite.transaction do
      company = Company.lock.find(company.id)
      employee.lock!
      actor = revalidate_write_access ? revalidate_write_access.call : lock_inviter!(company, actor)
      raise Error.new("Digital W-9 invites apply only to contractors.", field: :employee_id) unless employee.contractor?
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
      ModuleSwitch.with_open!(company, W9Digital::KEY) do
        EmployeeW9Invite.where(company_id: company.id, employee_id: employee.id, status: "pending")
          .lock.find_each do |existing|
            existing.update!(status: "revoked", revoked_at: now)
          end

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
      end
    end

    delivery_status = W9Notifications::InviteEmail.deliver_invite(invite: invite, token: raw_token)
    CreateResult.new(invite: invite, raw_token: raw_token, delivery_status: delivery_status)
  end

  def self.send_otp!(invite:, ip_address: nil, user_agent: nil)
    ensure_invite_usable!(invite)

    code = format("%06d", SecureRandom.random_number(1_000_000))
    invite.with_lock do
      now = Time.current
      ensure_invite_usable!(invite, at: now)
      if invite.delivery_blocked? || EmployeeW9Invite.blocking_delivery_for(
        company_id: invite.company_id, employee_id: invite.employee_id, email: invite.recipient_email
      ).present?
        raise Error.new(
          "This email address could not receive the W-9 email. Ask the requester to update your email address and send a new link.",
          field: :base,
          code: "invite_delivery_blocked"
        )
      end
      if invite.otp_locked_out?
        raise LockedOut.new("Too many incorrect verification codes. Request a new W-9 invite from the requester.", code: "otp_locked")
      end

      if invite.otp_sent_at && invite.otp_sent_at > now - W9Digital::OTP_RESEND_COOLDOWN
        raise LockedOut.new("Wait one minute before sending another code.", code: "otp_resend_cooldown")
      end

      invite.update!(
        otp_verified_at: nil,
        otp_session_digest: nil,
        w9_signing_preview: nil,
        otp_digest: EmployeeW9Invite.digest_otp(code, token_digest: invite.token_digest),
        otp_sent_at: now,
        otp_expires_at: now + W9Digital::OTP_LIFETIME
      )
      invite.append_access_event!(event: "otp_sent", ip_address: ip_address, user_agent: user_agent, at: now)
    end

    W9Notifications::InviteEmail.deliver_otp(invite: invite, code: code)
    code
  end

  def self.verify_otp!(invite:, code:, ip_address: nil, user_agent: nil)
    ensure_invite_usable!(invite)
    cleaned = code.to_s.strip
    raise Error.new("Enter the 6-digit verification code sent to your email.", field: :code) unless cleaned.match?(/\A\d{6}\z/)

    session_token = nil
    failure = nil

    invite.with_lock do
      now = Time.current
      ensure_invite_usable!(invite, at: now)
      if invite.otp_locked_out?
        failure = LockedOut.new("Too many incorrect verification codes. Ask the requester for a new Form W-9 link.", code: "otp_locked")
        next
      end
      if invite.otp_digest.blank? || invite.otp_expired?(at: now)
        failure = Expired.new("That verification code expired. Send a new 6-digit code and try again.", code: "otp_expired")
        next
      end

      candidate = EmployeeW9Invite.digest_otp(cleaned, token_digest: invite.token_digest)
      unless ActiveSupport::SecurityUtils.secure_compare(candidate, invite.otp_digest)
        attempts = invite.otp_attempts + 1
        invite.update!(otp_attempts: attempts)
        if attempts >= W9Digital::OTP_MAX_ATTEMPTS
          failure = LockedOut.new("Too many incorrect verification codes. Ask the requester for a new Form W-9 link.", code: "otp_locked")
        else
          remaining = W9Digital::OTP_MAX_ATTEMPTS - attempts
          failure = Error.new("Incorrect verification code. #{remaining} #{remaining == 1 ? 'attempt' : 'attempts'} remaining.", field: :code, code: "otp_invalid")
        end
        next
      end

      session_token = SecureRandom.urlsafe_base64(32)
      invite.update!(
        otp_attempts: 0,
        otp_verified_at: now,
        otp_session_digest: EmployeeW9Invite.digest_token(session_token),
        otp_digest: nil,
        otp_expires_at: nil
      )
      invite.append_access_event!(event: "otp_verified", ip_address: ip_address, user_agent: user_agent, at: now)
    end

    raise failure if failure

    OtpVerifyResult.new(invite: invite, session_token: session_token)
  end

  def self.ensure_invite_usable!(invite, at: Time.current)
    raise Expired.new("This Form W-9 link has already been used.", code: "invite_completed") if invite.status == "completed"
    raise Expired.new("This Form W-9 link is no longer active.", code: "invite_revoked") if invite.status == "revoked"
    if invite.expired?(at: at)
      raise Expired.new("This Form W-9 link has expired. Ask the requester to send a new link.", code: "invite_expired")
    end
  end

  def self.ensure_verified_session!(invite, session_digest, at: Time.current)
    ensure_invite_usable!(invite, at: at)
    return if invite.usable_session_digest?(session_digest, at: at)

    raise VerificationRequired.new("Verify your email with a new code before continuing.", code: "otp_verification_required")
  end

  def self.lock_inviter!(company, user)
    actor = User.lock.find_by(id: user&.id)
    company.company_assignments.where(user_id: actor&.id).lock.load
    return actor if actor&.payroll_access_allowed? && actor.can_access_company?(company.id) &&
      (actor.client? ? !actor.client_viewer? : StaffRolePolicy.allowed?(actor, :payroll_operations, company: company))

    raise AccessDenied, "You do not have permission to send Form W-9 invites."
  end
  private_class_method :lock_inviter!
end
