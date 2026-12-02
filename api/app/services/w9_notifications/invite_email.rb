# frozen_string_literal: true

module W9Notifications
  # Emails for contractor Digital W-9 invites, 6-digit verification codes, and
  # receipt confirmations. Never includes a TIN, address, or Form W-9 values.
  module InviteEmail
    module_function

    def deliver_invite(invite:, token:)
      return :skipped unless delivery_ready?(invite.company, invite.recipient_email, "w9_invite")

      url = invite_url(token)
      brand = EmployeeEmails::Brand.for(invite.company)
      message = EmployeeEmails::Message.new(
        brand: brand,
        subject: "Form W-9 requested by #{brand.name}",
        heading: "Complete your Form W-9",
        paragraphs: [
          "#{brand.name} requested your Form W-9 (Rev. March 2024) for 1099-NEC tax reporting.",
          "Before signing electronically, you will verify this email address with a one-time 6-digit code.",
          "You are not required to sign electronically and may give #{brand.name} a signed paper Form W-9 instead."
        ],
        action: { label: "Open Form W-9", url: url },
        note: "This link works once and expires on #{EmployeeEmails::Message.guam_date(invite.expires_at)} (Guam time).",
        preheader: "Complete Form W-9 for #{brand.name}.",
        ignorable: true
      )
      deliver_message(invite.company, message.payload(to: invite.recipient_email),
        channel: "w9_invite",
        idempotency_key: "w9-invite-#{invite.id}-#{invite.token_digest.first(16)}")
    end

    def deliver_otp(invite:, code:)
      return :skipped unless delivery_ready?(invite.company, invite.recipient_email, "w9_otp")

      brand = EmployeeEmails::Brand.for(invite.company)
      message = EmployeeEmails::Message.new(
        brand: brand,
        subject: "Your Form W-9 verification code",
        heading: "Verify your email to open Form W-9",
        paragraphs: [
          "Enter this 6-digit verification code to open the Form W-9 request from #{brand.name}:",
          code.to_s
        ],
        note: "This code expires in #{W9Digital::OTP_LIFETIME.in_minutes.to_i} minutes and locks after #{W9Digital::OTP_MAX_ATTEMPTS} failed attempts.",
        preheader: "Your 6-digit Form W-9 verification code.",
        ignorable: true
      )
      deliver_message(invite.company, message.payload(to: invite.recipient_email),
        channel: "w9_otp",
        idempotency_key: "w9-otp-#{invite.id}-#{invite.otp_sent_at&.to_i}-#{invite.otp_digest.to_s.first(12)}")
    end

    def deliver_receipt(company:, email:, received_on:, submission_id:)
      return :skipped if email.blank?
      return :skipped unless delivery_ready?(company, email, "w9_receipt")

      brand = EmployeeEmails::Brand.for(company)
      formatted_date = received_on.strftime("%b %-d, %Y")
      message = EmployeeEmails::Message.new(
        brand: brand,
        subject: "Form W-9 received — #{brand.name}",
        heading: "We received your Form W-9",
        paragraphs: [
          "We received your signed Form W-9 (Rev. March 2024) for #{brand.name} on #{formatted_date}.",
          "Cornerstone Payroll is reviewing it. For your security, this email does not include your TIN or form entries."
        ],
        preheader: "Form W-9 received on #{formatted_date}.",
        ignorable: false
      )
      deliver_message(company, message.payload(to: email),
        channel: "w9_receipt",
        idempotency_key: "w9-receipt-#{submission_id}")
    end

    def invite_url(token)
      "#{PortalNotifications::Email.frontend_url}/w9#t=#{token}"
    end

    def delivery_ready?(company, email, channel)
      return false if email.blank?
      return false unless PortalNotifications.delivery_enabled? && PortalNotifications::Transport.configured?

      DemoOutbound.permit?(company: company, email: email, channel: channel)
    end

    def deliver_message(company, payload, channel:, idempotency_key:)
      response = DemoOutbound.scoped(company, channel: channel) do
        PortalNotifications::Transport.deliver(payload, idempotency_key: idempotency_key)
      end
      return :skipped if response["suppressed"]

      response["captured"] || response["staging_captured"] ? :captured : :sent
    rescue StandardError => error
      Rails.logger.warn("[W9Notifications::InviteEmail] Delivery failed (#{channel}): #{error.class}")
      :failed
    end
  end
end
