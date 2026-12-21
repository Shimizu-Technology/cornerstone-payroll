# frozen_string_literal: true

module W9Notifications
  # Tells the incident owner that a Form W-9 reached the wrong person and was
  # quarantined (onboarding spec v5 §8.4). The owner is every active admin of
  # the company's organization; that isn't configurable yet. The email names
  # the company only: no worker name, no taxpayer ID, nothing from the form.
  # QuarantinedNotice decides when to send it and retries it.
  module QuarantinedEmail
    CHANNEL = "w9_quarantined"

    module_function

    def recipients(company)
      User.active.where(organization_id: company.organization_id, role: :org_admin).where.not(email: [ nil, "" ])
        .order(:id).to_a.uniq(&:email)
    end

    def deliver(company:, to:, idempotency_key:)
      # Mail that is switched off or not set up is a failure, so it is retried.
      return :failed unless PortalNotifications.delivery_enabled? && PortalNotifications::Transport.configured?
      return :skipped unless InviteEmail.delivery_ready?(company, to, CHANNEL)

      message = EmployeeEmails::Message.new(
        brand: EmployeeEmails::Brand.for(company),
        subject: "A Form W-9 reached the wrong person — incident review needed",
        heading: "A Form W-9 was quarantined",
        paragraphs: [
          "A Form W-9 for #{company.name} was marked as having reached the wrong person, so it was quarantined.",
          "It can't be applied or downloaded. Open the W-9 incident list in Cornerstone Payroll to review it. " \
            "For security, this email doesn't include the form or anyone's name."
        ],
        preheader: "A Form W-9 for #{company.name} was quarantined.",
        ignorable: false,
        header_subtitle: InviteEmail::HEADER_SUBTITLE
      )
      InviteEmail.deliver_message(company, message.payload(to: to), channel: CHANNEL, idempotency_key: idempotency_key)
    rescue StandardError => error
      Rails.logger.warn("[W9Notifications::QuarantinedEmail] Delivery failed: #{error.class}")
      :failed
    end
  end
end
