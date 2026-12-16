# frozen_string_literal: true

class CableTicketService
  TTL = 1.minute
  MFA_VERIFIED_PREFIX = "mfa."

  class SessionFenced < StandardError; end

  def self.issue!(user:, company_id:, clerk_token_payload: nil, request: nil, auth_disabled: false)
    enforce_mfa = Rails.env.production? || !auth_disabled
    verified = enforce_mfa && MfaPolicy.required_for?(user: user) && MfaPolicy.verified_for?(user, clerk_token_payload)
    if enforce_mfa && MfaPolicy.required_for?(user: user) && !verified
      MfaPolicy.record_denial!(
        user: user, source: "cable_ticket", subject_name: user.name, payload: clerk_token_payload,
        request_id: request&.request_id, ip_address: request&.remote_ip, user_agent: request&.user_agent
      )
      raise MfaPolicy::VerificationRequired
    end

    session_ref_sha256 = session_ref_digest(clerk_token_payload)
    if session_ref_sha256.present? &&
        W4AssistedSigning.facilitator_session_digest_fenced?(user_id: user.id, session_ref_sha256: session_ref_sha256)
      raise SessionFenced, "Your Payroll session ended for an assisted W-4 handoff. Sign in again."
    end

    CableConnectionTicket.stale.delete_all

    ticket = SecureRandom.urlsafe_base64(32)
    # The digest binds this server-issued marker to the random ticket.
    ticket = MFA_VERIFIED_PREFIX + ticket if verified

    CableConnectionTicket.create!(
      user: user,
      company_id: company_id,
      token_digest: token_digest(ticket),
      session_ref_sha256: session_ref_sha256,
      expires_at: TTL.from_now
    )

    ticket
  end

  def self.consume(ticket)
    return nil unless ticket.is_a?(String) && ticket.present?

    consumed_ticket = nil

    CableConnectionTicket.transaction do
      consumed_ticket = CableConnectionTicket.lock.active.find_by(token_digest: token_digest(ticket))
      consumed_ticket&.update!(used_at: Time.current)
    end

    return nil unless consumed_ticket

    if consumed_ticket.session_ref_sha256.present?
      if W4AssistedSigning.facilitator_session_digest_fenced?(
          user_id: consumed_ticket.user_id,
          session_ref_sha256: consumed_ticket.session_ref_sha256
        )
        return nil
      end
    elsif W4AssistedSigning.facilitator_fenced_since?(
        user_id: consumed_ticket.user_id,
        since: consumed_ticket.created_at
      )
      return nil
    end

    payload = {
      "user_id" => consumed_ticket.user_id,
      "company_id" => consumed_ticket.company_id,
      "issued_at" => consumed_ticket.created_at
    }
    payload["mfa_verified"] = true if ticket.start_with?(MFA_VERIFIED_PREFIX)
    payload["session_ref_sha256"] = consumed_ticket.session_ref_sha256 if consumed_ticket.session_ref_sha256.present?
    payload
  end

  def self.session_ref_digest(clerk_token_payload)
    sid = clerk_token_payload.is_a?(Hash) ? clerk_token_payload["sid"] : nil
    return nil unless sid.is_a?(String) && sid.present?

    Digest::SHA256.hexdigest(sid)
  end

  def self.token_digest(ticket)
    OpenSSL::Digest::SHA256.hexdigest(ticket)
  end
end
