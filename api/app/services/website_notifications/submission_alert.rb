# frozen_string_literal: true

require "cgi"

module WebsiteNotifications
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
      first_error = nil
      outcomes = details[:recipients].map do |recipient|
        next :skipped unless DemoOutbound.permit?(company: company, organization: organization, email: recipient, channel: CHANNEL)

        key = "website-form-alert-#{reference_uuid}-#{Digest::SHA256.hexdigest(recipient.downcase)[0, 12]}"
        response = DemoOutbound.scoped(company, channel: CHANNEL, organization: organization) do
          PortalNotifications::Transport.deliver(payload(details.merge(to: recipient)), idempotency_key: key)
        end
        next :skipped if response["suppressed"]

        response["captured"] || response["staging_captured"] || response["local_captured"] ? :captured : :sent
      rescue StandardError => error
        first_error ||= error
        PayrollTelemetry.log(:warn, "website_form_alert_delivery_failed", error_class: error.class.name)
        :failed
      end
      raise first_error if first_error

      outcomes.include?(:sent) ? :sent : outcomes.find { |result| result == :captured } || :skipped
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

        settings = site.notification_settings
        recipients = if settings["alert_emails"].present?
          settings["alert_emails"].map { |address| address.to_s.strip.downcase }
            .select { |address| WebsitePageSchema.valid_application_url?("mailto:#{address}") }.uniq.first(5)
        else
          [ site.branding["contact_email"].to_s.strip ].grep(WebsitePublicFormIntake::EMAIL_PATTERN)
        end
        next nil if recipients.empty?

        if settings["include_details_in_email"] == true && site.template_key == "employer_business" &&
            %w[contact interest].include?(submission.form_kind)
          fields = submission.payload.slice("topic", "subject", "message").merge(
            "name" => submission.submitter_name, "email" => submission.submitter_email, "phone" => submission.submitter_phone
          ).compact_blank
          if submission.form_kind == "interest" && submission.payload["business_name"].present?
            fields["business_name"] = submission.payload["business_name"]
          end
        end

        {
          recipients: recipients,
          fields: fields,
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
      if details[:fields]
        details[:fields].each do |key, value|
          cleaned = key == "phone" ? WebsiteSensitivePatternRedactor.redact_phone(value) : WebsiteSensitivePatternRedactor.redact(value)
          lines << "#{key.humanize}: #{cleaned.first}"
        end
      else
        lines << "For privacy, this email doesn't include the visitor's name, contact details, or message."
      end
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
