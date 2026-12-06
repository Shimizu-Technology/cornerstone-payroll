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
      if demo_company && !DemoOutbound.permit?(company: demo_company, email: user.email, channel: "user_invite_email", user: user)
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
      response = DemoOutbound.scoped(demo_company) do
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
      return tax_only_invite_html(user: user, invited_by: invited_by, button_link: button_link, display_url: display_url) if user.tax_only?

      inviter = h(invited_by&.name.presence || invited_by&.email.presence || "An administrator")
      role = h(role_label(user))

      <<~HTML
        <!doctype html>
        <html>
          <head>
            <meta charset="utf-8">
            <meta name="viewport" content="width=device-width, initial-scale=1.0">
            <title>#{h(BRAND_NAME)} Invitation</title>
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
                              <span style="color: #ffffff; font-weight: bold; font-size: 16px; line-height: 36px;">CP</span>
                            </td>
                            <td style="padding-left: 10px; vertical-align: middle;">
                              <span style="font-size: 18px; font-weight: 700; color: #111827;">#{h(BRAND_NAME)}</span>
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
                          Team Invitation
                        </p>
                        <h1 style="margin: 0; color: #111827; font-size: 22px; line-height: 1.4; font-weight: 700;">
                          You've been invited to join<br>#{h(BRAND_NAME)}
                        </h1>
                      </td>
                    </tr>

                    <!-- Body -->
                    <tr>
                      <td style="padding: 20px 32px 0 32px; text-align: center;">
                        <p style="margin: 0; font-size: 14px; line-height: 1.7; color: #6b7280;">
                          #{inviter} has added you as <strong style="color: #111827;">#{role}</strong>.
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
                              <p style="margin: 0; font-size: 13px; line-height: 1.7; color: #374151;">
                                Click the button below to finish setting up your account for
                                <strong style="color: #111827;">#{h(user.email)}</strong>.
                                This link opens account setup directly.
                              </p>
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
                                Accept Invitation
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
                          If you already have an account, sign in normally.<br>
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

    def tax_only_invite_html(user:, invited_by:, button_link:, display_url:)
      inviter = h(invited_by&.name.presence || invited_by&.email.presence || "An administrator")
      role = h(role_label(user))
      entrance_url = TaxStaffAccess::EntranceUrl.resolve
      entrance_block = if entrance_url.present?
        <<~SNIPPET
          <p style="margin: 10px 0 0 0; font-size: 13px; line-height: 1.7; color: #374151;">
            After completing account and two-step sign-in setup, sign in at the
            <strong style="color: #111827;">Cornerstone Tax staff entrance</strong>:
            <a href="#{h(entrance_url)}" target="_blank" style="color: #2563eb; text-decoration: none; word-break: break-all;">#{h(entrance_url)}</a>
          </p>
        SNIPPET
      else
        <<~SNIPPET
          <p style="margin: 10px 0 0 0; font-size: 13px; line-height: 1.7; color: #374151;">
            After completing account and two-step sign-in setup, sign in at the
            <strong style="color: #111827;">Cornerstone Tax staff entrance</strong> to access your approved Tax practice work.
          </p>
        SNIPPET
      end

      <<~HTML
        <!doctype html>
        <html>
          <head>
            <meta charset="utf-8">
            <meta name="viewport" content="width=device-width, initial-scale=1.0">
            <title>#{h(TAX_STAFF_BRAND_NAME)} Staff Invitation</title>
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
                              <span style="color: #ffffff; font-weight: bold; font-size: 16px; line-height: 36px;">CT</span>
                            </td>
                            <td style="padding-left: 10px; vertical-align: middle;">
                              <span style="font-size: 18px; font-weight: 700; color: #111827;">#{h(TAX_STAFF_BRAND_NAME)} Staff</span>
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
                          Tax Staff Invitation
                        </p>
                        <h1 style="margin: 0; color: #111827; font-size: 22px; line-height: 1.4; font-weight: 700;">
                          Set up your sign-in for<br>#{h(TAX_STAFF_BRAND_NAME)}
                        </h1>
                      </td>
                    </tr>

                    <!-- Body -->
                    <tr>
                      <td style="padding: 20px 32px 0 32px; text-align: center;">
                        <p style="margin: 0; font-size: 14px; line-height: 1.7; color: #6b7280;">
                          #{inviter} has added you as <strong style="color: #111827;">#{role}</strong>.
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
                              <p style="margin: 0; font-size: 13px; line-height: 1.7; color: #374151;">
                                Click the button below to complete your Payroll identity account setup and enroll in two-step sign-in (MFA) for
                                <strong style="color: #111827;">#{h(user.email)}</strong>.
                                This link opens account setup directly.
                              </p>
                              #{entrance_block}
                              <p style="margin: 10px 0 0 0; font-size: 12px; line-height: 1.6; color: #4b5563;">
                                This Tax-only sign-in is for Cornerstone Tax staff access only and does not open the Payroll console or payroll records.
                              </p>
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
                                Accept Invitation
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
                          Complete account and two-step sign-in setup first, then sign in at the Cornerstone Tax staff entrance.<br>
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
