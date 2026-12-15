# frozen_string_literal: true

require "cgi"

module WebsiteNotifications
  # Tells a site's office that a public Website form arrived (#988). The email
  # names the site and the kind of form only: never the visitor's name,
  # contact details, or message, which stay in the Leads inbox behind sign-in.
  # It goes to the site's own branding contact email.
  module SubmissionAlert
    CHANNEL = "website_form_alert"
    FORM_LABELS = {
      "contact" => "contact request",
      "interest" => "interest request",
      "business_tax_inquiry" => "business tax inquiry"
    }.freeze

    module_function

    # Returns :sent, :captured, :skipped, or :failed.
    def deliver(organization_id:, company_id:, tenant_site_id:, reference_uuid:)
      return :skipped unless PortalNotifications.delivery_enabled? && PortalNotifications::Transport.configured?

      details = alert_details(organization_id: organization_id, company_id: company_id,
        tenant_site_id: tenant_site_id, reference_uuid: reference_uuid)
      return :skipped unless details

      organization, company = TenantScope.as_system(reason: "Check demo email rules for a website form alert") do
        [ Organization.find_by(id: organization_id), company_id && Company.find_by(id: company_id) ]
      end
      return :skipped unless organization
      return :skipped unless DemoOutbound.permit?(company: company, organization: organization, email: details[:to], channel: CHANNEL)

      response = DemoOutbound.scoped(company, channel: CHANNEL, organization: organization) do
        PortalNotifications::Transport.deliver(payload(details), idempotency_key: "website-form-alert-#{reference_uuid}")
      end
      return :skipped if response["suppressed"]

      response["captured"] || response["staging_captured"] || response["local_captured"] ? :captured : :sent
    end

    # Reads the stored submission through the audited Website system scope,
    # only after the isolated runtime checks pass (raises
    # RlsDatabase::IsolatedRuntimeNotReadyError otherwise, so the job retries).
    # nil when the site has no contact email, or the submission is gone,
    # purged, or already handled.
    def alert_details(organization_id:, company_id:, tenant_site_id:, reference_uuid:)
      RlsDatabase.verify_isolated_runtime!(ActiveRecord::Base.connection)
      TenantScope.as_website_system(
        reason: "Alert the office about a new website form",
        actor: "WebsiteFormSubmissionAlertJob",
        organization_id: organization_id,
        company_id: company_id,
        action: "website_form_submission#alert",
        metadata: { reference_uuid: reference_uuid }
      ) do
        site = TenantSite.find_by(id: tenant_site_id, organization_id: organization_id, company_id: company_id)
        submission = site&.form_submissions&.find_by(reference_uuid: reference_uuid)
        next nil unless submission && submission.status == "new" && submission.purged_at.nil?

        to = site.branding.to_h["contact_email"].to_s.strip
        next nil unless to.match?(WebsitePublicFormIntake::EMAIL_PATTERN)

        {
          to: to,
          site_name: site.branding.to_h["display_name"].to_s.strip.presence || site.site_host_label,
          form_label: FORM_LABELS.fetch(submission.form_kind, "website message"),
          redacted: submission.redacted_sensitive_patterns
        }
      end
    end

    def payload(details)
      lines = [
        "Someone sent a #{details[:form_label]} through the #{details[:site_name]} website.",
        "Sign in and open Website, then Leads, to read it and reply."
      ]
      if details[:redacted]
        lines << "We removed what looked like a Social Security, tax ID, or bank number from it before saving."
      end
      lines << "For privacy, this email doesn't include the visitor's name, contact details, or message."
      url = PortalNotifications::Email.frontend_url
      {
        from: PortalNotifications::Transport.from_email,
        to: details[:to],
        subject: "New #{details[:form_label]} from your website",
        text: "#{(lines + [ url ]).join("\n\n")}\n",
        html: <<~HTML
          <!doctype html>
          <html lang="en"><body style="font-family: Arial, sans-serif; color: #1f2937; line-height: 1.5;">
            #{lines.map { |line| "<p>#{CGI.escapeHTML(line)}</p>" }.join("\n    ")}
            <p><a href="#{CGI.escapeHTML(url)}">#{CGI.escapeHTML(url)}</a></p>
          </body></html>
        HTML
      }
    end
  end
end
