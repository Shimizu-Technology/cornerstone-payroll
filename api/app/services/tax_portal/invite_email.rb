# frozen_string_literal: true

module TaxPortal
  # The Tax Client Portal invite email (p4.06, portal invites at scale): the
  # firm's name, one button to the single-use invite URL, when it expires and
  # who to ask for help. Never carries return data or anything about the
  # taxpayer beyond the address it goes to.
  #
  # Two wordings, chosen by carried_over?:
  # - new: "<firm> has set up a secure client portal for you".
  # - carried_over: for a client who had a login on the firm's old portal
  #   (a self link the Phase 4 migration staged, legacy_portal_login): the
  #   portal "has moved", and the old password doesn't carry over.
  #
  # The firm's name, and the help line's email and phone, come from Tax
  # Practice settings when set; replies go to that email.
  #
  # Sent only when the organization is released from the Tax email hold
  # (TaxPortal::EmailHold), portal email delivery is configured and
  # DemoOutbound permits the address. A held email and a demo organization's
  # refusal are each recorded in tax_audit_logs. The token sits in the URL
  # fragment, so no server or request log sees it.
  module InviteEmail
    CHANNEL = "tax_portal_invite"
    TEMPLATES = %w[new carried_over].freeze
    # The firm as the email names it: its display name from Tax Practice
    # settings (or the organization's name), and its email and phone if set.
    Firm = Data.define(:name, :email, :phone)

    module_function

    def delivery_configured?
      PortalNotifications.delivery_enabled? && PortalNotifications::Transport.configured?
    end

    def delivery_allowed_for?(organization)
      delivery_configured? && TaxPortal::EmailHold.released?(organization)
    end

    # Whether the invite goes out with the "moved to a new portal" wording:
    # a self link of a client who had a login on the old portal.
    def carried_over?(link)
      return false unless link&.relationship == "self"
      return true if link.legacy_portal_login

      # In the organization's Tax staff scope (the caller's, or its own), so
      # forced RLS sees the client's other links.
      TenantScope.with_tax_staff(link.organization_id) do
        TaxClientAccountLink.uncached do
          TaxClientAccountLink.where(organization_id: link.organization_id, tax_client_id: link.tax_client_id,
            relationship: "self", legacy_portal_login: true).exists?
        end
      end
    end

    def template_for(link)
      carried_over?(link) ? "carried_over" : "new"
    end

    # Read in the organization's Tax staff scope (the caller's, or its own).
    # Falls back to the organization's name alone if settings can't be read.
    def firm_for(organization)
      setting = TenantScope.with_tax_staff(organization.id) { TaxPracticeSetting.current_for(organization) }
      Firm.new(name: setting.firm_name.presence || organization.name, email: setting.firm_email.presence,
        phone: setting.firm_phone.presence)
    rescue StandardError => error
      Rails.logger.warn("[TaxPortal::InviteEmail] Firm settings lookup failed: #{error.class}")
      Firm.new(name: organization.name, email: nil, phone: nil)
    end

    # The email for one invite. firm: a Firm. template: new or carried_over.
    def message(firm:, url:, expires_at:, template:)
      raise ArgumentError, "Unknown invite template #{template.inspect}" unless TEMPLATES.include?(template)

      brand = EmployeeEmails::Brand.new(name: firm.name.to_s.squish, app_name: "Client Portal", logo_url: nil,
        primary_color: nil, help_email: firm.email)
      paragraphs = if template == "carried_over"
        [
          "#{brand.name} has moved to a new secure client portal. You can follow your returns, see what we need from you and send papers there.",
          "Tap the button to set up your new sign-in. Your old portal password doesn't carry over."
        ]
      else
        [
          "#{brand.name} has set up a secure client portal for you. You can follow your returns, see what we need from you and send papers from your phone or computer.",
          "Tap the button to set up your sign-in."
        ]
      end
      EmployeeEmails::Message.new(
        brand: brand,
        subject: template == "carried_over" ? "#{brand.name} has a new client portal" : "Your #{brand.name} client portal is ready",
        heading: template == "carried_over" ? "Your client portal has moved" : "Your client portal is ready",
        paragraphs: paragraphs,
        action: { label: "Set up my portal", url: url },
        note: [
          "This link works once and expires on #{EmployeeEmails::Message.guam_date(expires_at)} (Guam time).",
          help_line(brand.name, firm)
        ].join(" "),
        preheader: template == "carried_over" ? "Set up your sign-in on #{brand.name}'s new client portal." :
          "Set up your #{brand.name} client portal.",
        ignorable: true,
        footer_lines: [
          "You're getting this because you're a client of #{brand.name}. If you weren't expecting it, you can ignore this email.",
          "Sent by #{EmployeeEmails::Message::PRODUCT} on behalf of #{brand.name}"
        ]
      )
    end

    def help_line(name, firm)
      reach = [ firm.email, firm.phone ].compact
      return "Questions, or need a new link? Contact #{name}." if reach.empty?

      "Questions, or need a new link? Contact #{name} at #{reach.join(' or ')}."
    end

    # :sent, :captured, :held, :skipped, :rate_limited or :failed.
    # :rate_limited means the mail service turned this send away for now
    # (HTTP 429); the caller may wait and try again with the same link.
    # on_rate_limit, if given, is called first with the service's
    # Retry-After seconds (or nil).
    def deliver(organization:, link:, raw_token:, template: nil, on_rate_limit: nil)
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

      message = message(firm: firm_for(organization), url: url, expires_at: link.invite_expires_at,
        template: template || template_for(link))
      response = DemoOutbound.scoped(nil, channel: CHANNEL, organization: organization) do
        PortalNotifications::Transport.deliver(message.payload(to: email),
          idempotency_key: "tax-portal-invite-#{link.id}-#{link.invite_token_digest.to_s.first(16)}")
      end
      return :skipped if response["suppressed"]

      response["captured"] || response["staging_captured"] ? :captured : :sent
    rescue Resend::Error::RateLimitExceededError => error
      Rails.logger.warn("[TaxPortal::InviteEmail] Mail service rate limit reached")
      on_rate_limit&.call(error.retry_after)
      :rate_limited
    rescue StandardError => error
      Rails.logger.warn("[TaxPortal::InviteEmail] Delivery failed: #{error.class}")
      :failed
    end
  end
end
