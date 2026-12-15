# frozen_string_literal: true

module TaxPortal
  # The Tax Client Portal activation email (p4.06): the firm's name, one
  # button to the single-use invite URL, and when it expires. Never carries
  # return data or anything about the taxpayer beyond the address it goes to.
  #
  # Sent only when the organization is released from the Tax email hold
  # (TaxPortal::EmailHold), portal email delivery is configured and
  # DemoOutbound permits the address. A held email and a demo organization's
  # refusal are each recorded in tax_audit_logs. The token sits in the URL fragment, so no
  # server or request log sees it.
  module InviteEmail
    CHANNEL = "tax_portal_invite"

    module_function

    def delivery_configured?
      PortalNotifications.delivery_enabled? && PortalNotifications::Transport.configured?
    end

    def delivery_allowed_for?(organization)
      delivery_configured? && TaxPortal::EmailHold.released?(organization)
    end

    # :sent, :captured, :held, :skipped or :failed.
    def deliver(organization:, link:, raw_token:)
      if TaxPortal::EmailHold.held?(organization)
        TaxPortal::EmailHold.audit_held!(organization: organization, action: "tax_portal_email#held", actor: Current.user,
          resource_type: "TaxClientAccountLink", resource_id: link&.id&.to_s, tax_client_id: link&.tax_client_id,
          channel: CHANNEL)
        return :held
      end

      url = StaffPortalAccessService.invite_url(organization, raw_token)
      email = link.invited_email
      return :skipped if url.nil? || email.blank? || !delivery_configured?
      return :skipped unless DemoOutbound.organization_permit?(organization: organization, email: email, channel: CHANNEL)

      brand = EmployeeEmails::Brand.new(name: organization.name.to_s.squish, app_name: "Tax Client Portal", logo_url: nil,
        primary_color: nil, help_email: nil)
      message = EmployeeEmails::Message.new(
        brand: brand,
        subject: "Activate your #{brand.name} client portal",
        heading: "Your client portal is ready",
        paragraphs: [
          "#{brand.name} has moved to a new secure client portal, where you can review your returns, sign forms and upload documents.",
          "Activate your account with the button below. You'll create a new sign-in; your old portal password doesn't carry over."
        ],
        action: { label: "Activate my portal", url: url },
        note: "This link works once and expires on #{EmployeeEmails::Message.guam_date(link.invite_expires_at)} (Guam time). " \
              "If it expires, ask #{brand.name} to send a new one.",
        preheader: "Activate your #{brand.name} client portal.",
        ignorable: true,
        footer_lines: [
          "You're getting this because you're a client of #{brand.name}. If you weren't expecting it, you can ignore this email.",
          "Sent by #{EmployeeEmails::Message::PRODUCT} on behalf of #{brand.name}"
        ]
      )
      response = DemoOutbound.scoped(nil, channel: CHANNEL, organization: organization) do
        PortalNotifications::Transport.deliver(message.payload(to: email),
          idempotency_key: "tax-portal-invite-#{link.id}-#{link.invite_token_digest.to_s.first(16)}")
      end
      return :skipped if response["suppressed"]

      response["captured"] || response["staging_captured"] ? :captured : :sent
    rescue StandardError => error
      Rails.logger.warn("[TaxPortal::InviteEmail] Delivery failed: #{error.class}")
      :failed
    end
  end
end
