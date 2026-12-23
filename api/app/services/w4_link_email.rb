# frozen_string_literal: true

# Emails for the login-free W-4 link: the link itself and its 6-digit code.
# Neither says anything about pay, withholding entries or the SSN. Real email
# stays off unless PORTAL_EMAIL_NOTIFICATIONS_ENABLED=true, as for every
# employee email, and a demo company only reaches approved addresses.
module W4LinkEmail
  HEADER_SUBTITLE = "Form W-4"
  INVITE_CHANNEL = "w4_link_invite"
  OTP_CHANNEL = "w4_link_otp"
  PATH = "/w4"

  module_function

  # Returns :sent, :captured, :skipped or :failed, and records it on the link.
  # idempotency_key: one per send, so the provider drops a repeat.
  def deliver_invite(invite:, token:, form_request:, idempotency_key: nil)
    return record!(invite, :skipped) if invite.delivery_blocked?
    return record!(invite, :skipped) unless delivery_ready?(invite.company, invite.recipient_email, INVITE_CHANNEL)

    brand = EmployeeEmails::Brand.for(invite.company)
    status, message_id = deliver(invite.company, invite_message(brand, invite, token, form_request).payload(to: invite.recipient_email),
      channel: INVITE_CHANNEL, idempotency_key: idempotency_key || "w4-link-#{invite.id}-#{invite.token_digest.first(16)}")
    record!(invite, status, message_id: message_id)
  end

  def invite_message(brand, invite, token, form_request)
    paragraphs = form_request.paragraphs(brand.name).map do |paragraph|
      # The optional-update wording points at the app; a link doesn't need it.
      paragraph.sub(" in its employee app", "")
    end
    paragraphs << "You don't need an account. Open the link, enter the 6-digit code we email you, then fill in and sign your Form W-4. " \
      "It takes about 10 minutes, and you'll need your Social Security number."
    paragraphs << "You can give #{brand.name} a signed paper Form W-4 instead."
    EmployeeEmails::Message.new(
      brand: brand,
      subject: form_request.subject,
      heading: form_request.subject,
      paragraphs: paragraphs,
      action: { label: "Open your Form W-4", url: invite_url(token) },
      note: "This link is just for you. It works until #{EmployeeEmails::Message.guam_date(invite.expires_at)} (Guam time). " \
        "If you didn't expect it, open it and choose This wasn't meant for me.",
      preheader: form_request.preheader,
      ignorable: true,
      header_subtitle: HEADER_SUBTITLE
    )
  end

  def deliver_otp(invite:, code:)
    return :skipped unless delivery_ready?(invite.company, invite.recipient_email, OTP_CHANNEL)

    brand = EmployeeEmails::Brand.for(invite.company)
    message = EmployeeEmails::Message.new(
      brand: brand,
      subject: "Your Form W-4 verification code",
      heading: "Verify your email to open Form W-4",
      paragraphs: [ "Enter this 6-digit code to open the Form W-4 request from #{brand.name}:", code.to_s ],
      note: "This code expires in #{W4LinkRules::OTP_LIFETIME.in_minutes.to_i} minutes and locks after " \
        "#{W4LinkRules::OTP_MAX_ATTEMPTS} wrong tries.",
      preheader: "Your 6-digit Form W-4 verification code.",
      ignorable: true,
      header_subtitle: HEADER_SUBTITLE
    )
    status, = deliver(invite.company, message.payload(to: invite.recipient_email), channel: OTP_CHANNEL,
      idempotency_key: "w4-link-otp-#{invite.id}-#{invite.otp_sent_at&.to_i}-#{invite.otp_digest.to_s.first(12)}")
    status
  end

  # The token goes after #, so it never reaches a server log or a referrer.
  def invite_url(token)
    "#{PortalNotifications::Email.frontend_url}#{PATH}#t=#{token}"
  end

  def delivery_ready?(company, email, channel)
    return false if email.blank?
    return false unless PortalNotifications.delivery_enabled? && PortalNotifications::Transport.configured?

    DemoOutbound.permit?(company: company, email: email, channel: channel)
  end

  def deliver(company, payload, channel:, idempotency_key:)
    response = LocalDeployment::MailEvents.message(channel: channel, company: -> { company }, upstream: -> { Array(payload[:to] || payload["to"]) }) do
      DemoOutbound.scoped(company, channel: channel) do
        PortalNotifications::Transport.deliver(payload, idempotency_key: idempotency_key)
      end
    end
    return [ :skipped, nil ] if response["suppressed"]
    return [ :captured, nil ] if response["captured"] || response["staging_captured"] || response["local_captured"]

    message_id = response["id"].first(255).presence if response["id"].is_a?(String)
    [ :sent, message_id ]
  rescue StandardError => error
    Rails.logger.warn("[W4LinkEmail] Delivery failed (#{channel}): #{error.class}")
    [ :failed, nil ]
  end

  def record!(invite, status, message_id: nil)
    return status unless invite.persisted?

    invite.with_lock do
      attrs = { delivery_status: status.to_s, delivery_status_at: Time.current }
      attrs[:provider_message_id] = message_id if message_id.present?
      invite.update!(attrs)
    end
    status
  end
end
