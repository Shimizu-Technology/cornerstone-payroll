# frozen_string_literal: true

require "cgi"
require "digest"

class UserInviteEmailService
  BRAND_NAME = "Cornerstone Payroll"
  TAX_STAFF_BRAND_NAME = "Cornerstone Tax"
  IDEMPOTENCY_KEY_PREFIX = "user-invite-v1-"
  ROLE_LABELS = {
    "super_admin" => "Super Admin",
    "org_admin" => "Organization Admin",
    "admin" => "Admin",
    "manager" => "Manager",
    "accountant" => "Accountant",
    "employee" => "Employee",
    "portal_employee" => "Employee",
    "tax_only" => "Cornerstone Tax Staff"
  }.freeze
  EMAIL_STATUSES = %w[queued sent captured refused skipped failed].freeze
  # Where a Tax-only invite sends staff after setup: :legacy (the shared-login
  # staff entrance, url when configured), :native (Payroll's own Tax
  # workspace, url when FRONTEND_URL is usable) or :unavailable (shared login
  # retired and native Tax not on yet).
  TaxOnlyDestination = Data.define(:kind, :url)

  class << self
    # Returns true, :captured, :refused (a demo login's address is not on the
    # allow-list, so nothing is sent), :skipped (email delivery isn't
    # configured here) or false. Each outcome is also saved on the user as
    # invite_email_status, so staff see a send that never went out.
    #
    # invitation_url is the Clerk invitation's own URL. Production Clerk is
    # invite-only and the first Payroll sign-in binds through the accepted
    # invitation, so the email links there: Clerk accepts the ticket and
    # forwards to the app's /login with __clerk_ticket, where the embedded
    # Clerk widget finishes sign-up. Without a usable URL nothing is sent.
    #
    # clerk_invitation_id, when given, is the invitation this email is for:
    # the outcome is saved only while the user still has that invitation, so
    # a stale send can't overwrite a newer invite's status.
    def send_invite(user:, invited_by:, invitation_url: nil, clerk_invitation_id: nil)
      record = ->(outcome) { record_email_status(user, outcome, clerk_invitation_id: clerk_invitation_id) }
      demo_company = DemoOutbound.demo_company_for(user)
      demo_organization = DemoOutbound.demo_organization_for(user)
      if (demo_company || demo_organization) && !DemoOutbound.permit?(company: demo_company, organization: demo_organization,
          email: user.email, channel: "user_invite_email", user: user)
        return record.call(:refused)
      end
      unless acceptance_url?(invitation_url)
        Rails.logger.error("[InviteEmail] Not sent user_id=#{user.id}: no invitation acceptance URL")
        return record.call(false)
      end
      unless configured?
        Rails.logger.error("[InviteEmail] Skipped user_id=#{user.id}: email delivery is not configured")
        return record.call(:skipped)
      end

      button_link = invitation_url
      display_url = invitation_url

      key = idempotency_key(user: user, clerk_invitation_id: clerk_invitation_id, invitation_url: invitation_url)
      response = DemoOutbound.scoped(demo_company, organization: demo_organization) do
        StagingMailTransport.deliver(
          {
            from: from_email,
            to: user.email,
            subject: invite_subject(user),
            html: invite_html(user: user, invited_by: invited_by, button_link: button_link, display_url: display_url)
          },
          options: { idempotency_key: key }
        )
      end
      return record.call(:refused) if response["suppressed"]

      if StagingOutboundPolicy.staging? && response["staging_captured"]
        Rails.logger.info("[InviteEmail] STAGING captured invite user_id=#{user.id}; no email was sent")
        return record.call(:captured)
      end
      if response["local_captured"]
        Rails.logger.info("[InviteEmail] LOCAL captured invite user_id=#{user.id}; no email was sent")
        return record.call(:captured)
      end

      # Resend's Ruby client returns an HTTParty::Response whose parsed keys are
      # symbols (:id), while internal stubs/captures may use string keys ("id").
      message_id = response[:id].presence || response["id"].presence
      Rails.logger.info("[InviteEmail] Sent invite user_id=#{user.id} to #{LogRedaction.email(user.email)} id=#{message_id}") unless StagingOutboundPolicy.staging?
      record.call(true)
    rescue StandardError => e
      if StagingOutboundPolicy.staging?
        Rails.logger.error("[InviteEmail] Failed user_id=#{user.id}: #{e.class}; content redacted")
      else
        Rails.logger.error("[InviteEmail] Failed user_id=#{user.id} to #{LogRedaction.email(user.email)}: #{e.class}")
      end
      record.call(false)
    end

    # Saves the outcome on the user and returns it unchanged. With a
    # clerk_invitation_id, only while the user still holds that invitation.
    # A failure to save is logged; it never turns a sent email into a failed one.
    def record_email_status(user, outcome, clerk_invitation_id: nil)
      status = case outcome
      when true then "sent"
      when false then "failed"
      else outcome.to_s
      end
      raise ArgumentError, "unknown invite email status #{status}" unless EMAIL_STATUSES.include?(status)
      return outcome unless user.persisted?

      scope = User.where(id: user.id)
      scope = scope.where(clerk_invitation_id: clerk_invitation_id) if clerk_invitation_id.present?
      now = Time.current
      if scope.update_all(invite_email_status: status, invite_email_status_at: now) == 1
        user.invite_email_status = status
        user.invite_email_status_at = now
        user.clear_attribute_changes(%w[invite_email_status invite_email_status_at])
      end
      outcome
    rescue ActiveRecord::ActiveRecordError => e
      Rails.logger.error("[InviteEmail] Could not record status=#{status} user_id=#{user.id}: #{e.class}")
      outcome
    end

    # Deterministic Resend idempotency key derived from stable invitation
    # identifiers (never wall-clock time). Retries of the same invite share one
    # key so Resend deduplicates them for 24 hours; regenerating the invite
    # changes clerk_invitation_id, invite_nonce_digest, or invitation_url and
    # produces a distinct key.
    def idempotency_key(user:, clerk_invitation_id: nil, invitation_url: nil)
      invitation_ref = clerk_invitation_id.presence || user.clerk_invitation_id.presence
      nonce_digest = if clerk_invitation_id.blank? || user.clerk_invitation_id == clerk_invitation_id
        user.invite_nonce_digest.presence
      end
      url_digest = invitation_url.present? ? Digest::SHA256.hexdigest(invitation_url.to_s) : nil
      digest_input = [ user.id, invitation_ref, nonce_digest, url_digest ].map(&:to_s).join(":")
      "#{IDEMPOTENCY_KEY_PREFIX}#{Digest::SHA256.hexdigest(digest_input)[0, 48]}"
    end

    def acceptance_url?(url)
      uri = URI.parse(url.to_s)
      %w[https http].include?(uri.scheme) && uri.host.present?
    rescue URI::InvalidURIError
      false
    end

    def configured?
      unless StagingMailTransport.available?
        Rails.logger.warn("[InviteEmail] RESEND_API_KEY not configured; skipping invite email")
        return false
      end

      if from_email.blank?
        Rails.logger.warn("[InviteEmail] RESEND_FROM_EMAIL not configured; skipping invite email")
        return false
      end

      true
    end

    private

    def from_email
      ENV["RESEND_FROM_EMAIL"].presence || ENV["MAILER_FROM_EMAIL"].presence
    end

    def h(value)
      CGI.escapeHTML(value.to_s)
    end

    def invite_subject(user)
      return "You're invited to #{TAX_STAFF_BRAND_NAME} Staff Access" if user.tax_only?
      if user.client?
        firm = firm_name(user)
        business = client_business_name(user)
        return "#{firm} invited you to #{business} on #{BRAND_NAME}" if firm && business
        return "#{firm} invited you to #{BRAND_NAME}" if firm
      end

      "You're invited to #{BRAND_NAME}"
    end

    def role_label(user)
      if user.client?
        user.client_viewer? ? "Client viewer" : "Client manager"
      elsif user.tax_only?
        grant = TaxStaffAccessGrant.active_grant_for_user(user)
        tax_role_label = case grant&.tax_role
        when "admin" then "Admin"
        when "employee" then "Employee"
        end
        tax_role_label ? "Cornerstone Tax Staff (#{tax_role_label})" : ROLE_LABELS.fetch("tax_only")
      else
        ROLE_LABELS.fetch(user.role.to_s) { user.role.to_s.tr("_", " ").split.map(&:capitalize).join(" ") }
      end
    end

    def invite_html(user:, invited_by:, button_link:, display_url:)
      if user.tax_only?
        destination = tax_only_destination(user)
        render_invite_template(
          user: user,
          invited_by: invited_by,
          button_link: button_link,
          display_url: display_url,
          title: "#{TAX_STAFF_BRAND_NAME} Staff Invitation",
          monogram: "CT",
          brand_heading: "#{TAX_STAFF_BRAND_NAME} Staff",
          eyebrow: "Tax Staff Invitation",
          heading_html: "Set up your sign-in for<br>#{h(TAX_STAFF_BRAND_NAME)}",
          info_body_html: tax_only_info_body_html(user, destination),
          footer_first_line: tax_only_footer_first_line(destination)
        )
      elsif user.client?
        firm = firm_name(user)
        business = client_business_name(user)
        inviter = h(invited_by&.name.presence || invited_by&.email.presence || "Someone")
        added = [ inviter, (" at #{h(firm)}" if firm), " added you", (" to #{h(business)}" if business), "." ].join
        render_invite_template(
          user: user,
          invited_by: invited_by,
          button_link: button_link,
          display_url: display_url,
          title: "#{BRAND_NAME} Invitation",
          monogram: "CP",
          brand_heading: BRAND_NAME,
          eyebrow: "Invitation",
          heading_html: business ? "You're invited to<br>#{h(business)}" : "You've been invited to join<br>#{h(BRAND_NAME)}",
          role_line_html: "#{added} #{h(client_can_do(user))}",
          info_body_html: client_info_body_html(user),
          button_label: "Set up my sign-in",
          footer_first_line: "If you already have a sign-in, use it to sign in."
        )
      else
        render_invite_template(
          user: user,
          invited_by: invited_by,
          button_link: button_link,
          display_url: display_url,
          title: "#{BRAND_NAME} Invitation",
          monogram: "CP",
          brand_heading: BRAND_NAME,
          eyebrow: "Team Invitation",
          heading_html: "You've been invited to join<br>#{h(BRAND_NAME)}",
          info_body_html: payroll_info_body_html(user),
          footer_first_line: "If you already have an account, sign in normally."
        )
      end
    end

    def firm_name(user)
      user.organization&.name.to_s.squish.presence
    end

    # The business a client login is for, when it is for exactly one.
    def client_business_name(user)
      names = user.company_assignments.active_access.includes(:company).filter_map { |assignment| assignment.company&.name.to_s.squish.presence }.uniq
      names.one? ? names.first : nil
    end

    def client_can_do(user)
      return "You can look at payroll, but you can't change anything." if user.client_viewer?

      client_approves_payroll?(user) ? "You can send payroll files and approve payroll." : "You can send payroll files and messages."
    end

    # Approving is mentioned only when every business this login is for asks
    # its clients to approve each payroll.
    def client_approves_payroll?(user)
      companies = user.company_assignments.active_access.includes(:company).filter_map(&:company)
      companies = [ user.company ].compact if companies.empty?
      companies.any? && companies.all?(&:client_payroll_approval_required?)
    end

    # Sign-in asks for a second step only where MfaPolicy requires one, and
    # then a texted code or an authenticator app both work (Login's setup
    # step and Clerk's account settings offer each), so the email names both.
    def client_info_body_html(user)
      second_step = if MfaPolicy.required_for?(user: user)
        " Then add a second step to keep payroll safe: your mobile number for a texted code, or an authenticator app. " \
          "You'll enter a code from it each time you sign in."
      else
        ""
      end
      <<~SNIPPET
        <p style="margin: 0; font-size: 13px; line-height: 1.7; color: #374151;">
          Tap the button below to set up your sign-in for
          <strong style="color: #111827;">#{h(user.email)}</strong>.
          You'll choose a password.#{second_step}
        </p>
      SNIPPET
    end

    def payroll_info_body_html(user)
      <<~SNIPPET
        <p style="margin: 0; font-size: 13px; line-height: 1.7; color: #374151;">
          Click the button below to finish setting up your account for
          <strong style="color: #111827;">#{h(user.email)}</strong>.
          This link opens account setup directly.
        </p>
      SNIPPET
    end

    # Resolved once per invite, so the body and footer always agree.
    def tax_only_destination(user)
      organization = user.organization
      if TaxStaffAccess::EntranceUrl.legacy_entrance_open?(organization)
        TaxOnlyDestination.new(kind: :legacy, url: TaxStaffAccess::EntranceUrl.resolve)
      elsif TaxStaffAccess::EntranceUrl.native_workspace_on?(organization)
        TaxOnlyDestination.new(kind: :native, url: TaxStaffAccess::EntranceUrl.native_workspace_url)
      else
        TaxOnlyDestination.new(kind: :unavailable, url: nil)
      end
    end

    def tax_only_info_body_html(user, destination)
      entrance_block = case [ destination.kind, destination.url.present? ]
      when [ :legacy, true ]
        <<~SNIPPET
          <p style="margin: 10px 0 0 0; font-size: 13px; line-height: 1.7; color: #374151;">
            After completing account and two-step sign-in setup, sign in at the
            <strong style="color: #111827;">Cornerstone Tax staff entrance</strong>:
            <a href="#{h(destination.url)}" target="_blank" style="color: #2563eb; text-decoration: none; word-break: break-all;">#{h(destination.url)}</a>
          </p>
        SNIPPET
      when [ :legacy, false ]
        <<~SNIPPET
          <p style="margin: 10px 0 0 0; font-size: 13px; line-height: 1.7; color: #374151;">
            After completing account and two-step sign-in setup, sign in at the
            <strong style="color: #111827;">Cornerstone Tax staff entrance</strong> to access your approved Tax practice work.
          </p>
        SNIPPET
      when [ :native, true ]
        <<~SNIPPET
          <p style="margin: 10px 0 0 0; font-size: 13px; line-height: 1.7; color: #374151;">
            After completing account and two-step sign-in setup, sign in to
            <strong style="color: #111827;">#{h(BRAND_NAME)}</strong> and open <strong style="color: #111827;">Tax</strong>:
            <a href="#{h(destination.url)}" target="_blank" style="color: #2563eb; text-decoration: none; word-break: break-all;">#{h(destination.url)}</a>
          </p>
        SNIPPET
      when [ :native, false ]
        <<~SNIPPET
          <p style="margin: 10px 0 0 0; font-size: 13px; line-height: 1.7; color: #374151;">
            After completing account and two-step sign-in setup, sign in to
            <strong style="color: #111827;">#{h(BRAND_NAME)}</strong> and open <strong style="color: #111827;">Tax</strong> to access your approved Tax practice work.
          </p>
        SNIPPET
      else
        <<~SNIPPET
          <p style="margin: 10px 0 0 0; font-size: 13px; line-height: 1.7; color: #374151;">
            After completing account and two-step sign-in setup, ask your
            <strong style="color: #111827;">firm administrator</strong> where to sign in for your approved Tax practice work.
          </p>
        SNIPPET
      end

      <<~SNIPPET
        <p style="margin: 0; font-size: 13px; line-height: 1.7; color: #374151;">
          Click the button below to complete your Payroll identity account setup and enroll in two-step sign-in (MFA) for
          <strong style="color: #111827;">#{h(user.email)}</strong>.
          This link opens account setup directly.
        </p>
        #{entrance_block}
        <p style="margin: 10px 0 0 0; font-size: 12px; line-height: 1.6; color: #4b5563;">
          This Tax-only sign-in is for Cornerstone Tax staff access only and does not open the Payroll console or payroll records.
        </p>
      SNIPPET
    end

    def tax_only_footer_first_line(destination)
      case destination.kind
      when :native
        "Complete account and two-step sign-in setup first, then sign in to #{BRAND_NAME} and open Tax."
      when :unavailable
        "Complete account and two-step sign-in setup first, then ask your firm administrator where to sign in for Tax work."
      else
        "Complete account and two-step sign-in setup first, then sign in at the Cornerstone Tax staff entrance."
      end
    end

    def render_invite_template(
      user:,
      invited_by:,
      button_link:,
      display_url:,
      title:,
      monogram:,
      brand_heading:,
      eyebrow:,
      heading_html:,
      info_body_html:,
      footer_first_line:,
      role_line_html: nil,
      button_label: "Accept Invitation"
    )
      inviter = h(invited_by&.name.presence || invited_by&.email.presence || "An administrator")
      role = h(role_label(user))

      <<~HTML
        <!doctype html>
        <html>
          <head>
            <meta charset="utf-8">
            <meta name="viewport" content="width=device-width, initial-scale=1.0">
            <title>#{h(title)}</title>
          </head>
          <body style="margin: 0; padding: 0; background-color: #f3f4f6; font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', Roboto, Arial, sans-serif; -webkit-font-smoothing: antialiased;">
            <table role="presentation" width="100%" cellspacing="0" cellpadding="0" style="background-color: #f3f4f6;">
              <tr>
                <td align="center" style="padding: 40px 16px;">

                  <!-- Card -->
                  <table role="presentation" width="100%" cellspacing="0" cellpadding="0" style="max-width: 500px; background-color: #ffffff; border: 1px solid #e5e7eb; border-radius: 12px; overflow: hidden;">

                    <!-- Brand accent -->
                    <tr><td style="height: 4px; background: linear-gradient(90deg, #2563eb, #3b82f6); font-size: 0; line-height: 0;">&nbsp;</td></tr>

                    <!-- Logo -->
                    <tr>
                      <td style="padding: 32px 32px 0 32px; text-align: center;">
                        <table role="presentation" cellspacing="0" cellpadding="0" style="margin: 0 auto;">
                          <tr>
                            <td style="width: 36px; height: 36px; background-color: #2563eb; border-radius: 8px; text-align: center; vertical-align: middle;">
                              <span style="color: #ffffff; font-weight: bold; font-size: 16px; line-height: 36px;">#{h(monogram)}</span>
                            </td>
                            <td style="padding-left: 10px; vertical-align: middle;">
                              <span style="font-size: 18px; font-weight: 700; color: #111827;">#{h(brand_heading)}</span>
                            </td>
                          </tr>
                        </table>
                      </td>
                    </tr>

                    <!-- Divider -->
                    <tr>
                      <td style="padding: 24px 32px 0 32px;">
                        <table role="presentation" width="100%" cellspacing="0" cellpadding="0">
                          <tr><td style="height: 1px; background-color: #e5e7eb; font-size: 0;">&nbsp;</td></tr>
                        </table>
                      </td>
                    </tr>

                    <!-- Heading -->
                    <tr>
                      <td style="padding: 28px 32px 0 32px; text-align: center;">
                        <p style="margin: 0 0 10px 0; color: #2563eb; font-size: 11px; letter-spacing: 0.18em; text-transform: uppercase; font-weight: 700;">
                          #{h(eyebrow)}
                        </p>
                        <h1 style="margin: 0; color: #111827; font-size: 22px; line-height: 1.4; font-weight: 700;">
                          #{heading_html}
                        </h1>
                      </td>
                    </tr>

                    <!-- Body -->
                    <tr>
                      <td style="padding: 20px 32px 0 32px; text-align: center;">
                        <p style="margin: 0; font-size: 14px; line-height: 1.7; color: #6b7280;">
                          #{role_line_html || %(#{inviter} has added you as <strong style="color: #111827;">#{role}</strong>.)}
                        </p>
                      </td>
                    </tr>

                    <!-- Info box -->
                    <tr>
                      <td style="padding: 20px 32px 0 32px;">
                        <table role="presentation" width="100%" cellspacing="0" cellpadding="0" style="background-color: #eff6ff; border: 1px solid #bfdbfe; border-radius: 8px;">
                          <tr>
                            <td style="padding: 16px;">
                              <p style="margin: 0 0 4px 0; color: #2563eb; font-size: 10px; letter-spacing: 0.18em; text-transform: uppercase; font-weight: 700;">
                                Getting started
                              </p>
                              #{info_body_html}
                            </td>
                          </tr>
                        </table>
                      </td>
                    </tr>

                    <!-- CTA -->
                    <tr>
                      <td style="padding: 24px 32px 0 32px;" align="center">
                        <table role="presentation" cellspacing="0" cellpadding="0">
                          <tr>
                            <td style="border-radius: 6px; background-color: #2563eb;">
                              <a href="#{h(button_link)}" target="_blank" style="display: inline-block; padding: 13px 36px; color: #ffffff; text-decoration: none; font-size: 14px; font-weight: 700; letter-spacing: 0.01em;">
                                #{h(button_label)}
                              </a>
                            </td>
                          </tr>
                        </table>
                      </td>
                    </tr>

                    <!-- Fallback URL -->
                    <tr>
                      <td style="padding: 16px 32px 0 32px; text-align: center;">
                        <p style="margin: 0 0 3px 0; font-size: 11px; color: #6b7280;">Or open this link in your browser:</p>
                        <p style="margin: 0; font-size: 11px; word-break: break-all;">
                          <a href="#{h(button_link)}" style="color: #2563eb; text-decoration: none;">#{h(display_url)}</a>
                        </p>
                      </td>
                    </tr>

                    <!-- Footer -->
                    <tr>
                      <td style="padding: 28px 32px 32px 32px;">
                        <table role="presentation" width="100%" cellspacing="0" cellpadding="0">
                          <tr><td style="height: 1px; background-color: #e5e7eb; font-size: 0;">&nbsp;</td></tr>
                        </table>
                        <p style="margin: 16px 0 0 0; font-size: 11px; line-height: 1.6; color: #6b7280; text-align: center;">
                          #{h(footer_first_line)}<br>
                          If you were not expecting this invite, you can ignore this email.
                        </p>
                      </td>
                    </tr>

                  </table>
                  <!-- /Card -->

                </td>
              </tr>
            </table>
          </body>
        </html>
      HTML
    end
  end
end
