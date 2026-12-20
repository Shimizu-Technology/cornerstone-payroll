# frozen_string_literal: true

module OnboardingForms
  # A W-4 request to someone who already uses the employee app: it opens the
  # W-4 after they sign in with their own login. It goes to the email on file,
  # carries no token, and says nothing about pay. Real email stays off unless
  # PORTAL_EMAIL_NOTIFICATIONS_ENABLED=true, as for every employee email.
  module W4RequestEmail
    module_function

    CHANNEL = "employee_w4_request"
    W4_PATH = "/taxes/withholding/form"

    # Returns :sent, :captured, :skipped or :failed. idempotency_key: one per
    # send, so the provider drops a repeat of the same send.
    def deliver(employee:, link:, form_request:, idempotency_key: nil)
      return :skipped unless PortalNotifications.delivery_enabled? && PortalNotifications::Transport.configured?

      company = employee.company
      origin = EmployeeLinks::AppUrl.link_origin_for(company)
      to = employee.email.to_s.strip.presence
      return :failed unless origin && to

      url = form_request.online_open ? "#{origin}#{W4_PATH}" : origin
      LocalDeployment::MailEvents.message(channel: CHANNEL, company: -> { company }, upstream: -> { [ to ] }) do
        next :skipped unless DemoOutbound.permit?(company: company, email: to, channel: CHANNEL)

        response = DemoOutbound.scoped(company, channel: CHANNEL) do
          PortalNotifications::Transport.deliver(message(EmployeeEmails::Brand.for(company), form_request, url).payload(to: to),
            idempotency_key: idempotency_key || "employee-w4-request-#{link.id}-#{Time.current.to_i / 60}")
        end
        next :skipped if response["suppressed"]

        response["captured"] || response["staging_captured"] || response["local_captured"] ? :captured : :sent
      end
    rescue StandardError => error
      Rails.logger.warn("[OnboardingForms::W4RequestEmail] W-4 request for employee #{employee&.id} failed: #{error.class}")
      :failed
    end

    def message(brand, form_request, url)
      paragraphs = form_request.paragraphs(brand.name)
      paragraphs << "Sign in to #{brand.app_title} with your own login. #{form_request.after_sign_in_line}"
      EmployeeEmails::Message.new(
        brand: brand,
        subject: form_request.subject,
        heading: form_request.subject,
        paragraphs: paragraphs,
        action: { label: "Sign in", url: url },
        preheader: form_request.preheader,
        ignorable: true
      )
    end
  end
end
