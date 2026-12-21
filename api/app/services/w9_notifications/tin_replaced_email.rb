# frozen_string_literal: true

module W9Notifications
  # Tells a contractor that an applied Form W-9 replaced the taxpayer ID on
  # file (onboarding spec v5 §8.1), so a wrong or unauthorized change reaches
  # the person it belongs to. Never includes a TIN, not even its last digits.
  module TinReplacedEmail
    CHANNEL = "w9_tin_replaced"

    module_function

    # Sends to `to`, the address snapshotted at Apply
    # (TinReplacedNotice.recipient_metadata), never the one on file now.
    def deliver(company:, to:, review:)
      email = to.to_s.strip
      return :skipped if skip_reason(company, email)

      brand = EmployeeEmails::Brand.for(company)
      message = EmployeeEmails::Message.new(
        brand: brand,
        subject: "Your taxpayer ID on file changed — #{brand.name}",
        heading: "Your taxpayer ID on file was updated",
        paragraphs: [
          "#{brand.name} applied a Form W-9 that replaced the taxpayer ID they had on file for you.",
          "If you didn't sign a new Form W-9, or the change is wrong, contact #{brand.name} right away. " \
            "For your security, this email does not include your taxpayer ID."
        ],
        preheader: "A Form W-9 replaced the taxpayer ID #{brand.name} has on file for you.",
        ignorable: false,
        header_subtitle: InviteEmail::HEADER_SUBTITLE
      )
      InviteEmail.deliver_message(company, message.payload(to: email),
        channel: CHANNEL, idempotency_key: "w9-tin-replaced-#{review.id}")
    rescue StandardError => error
      Rails.logger.warn("[W9Notifications::TinReplacedEmail] Delivery failed: #{error.class}")
      :failed
    end

    # Why the notice can't be sent to this address, or nil.
    def skip_reason(company, email)
      return "no_email" if email.blank?
      return "invalid_email" unless EmployeeLinks.email_format?(email)
      return "email_not_sent" unless InviteEmail.delivery_ready?(company, email, CHANNEL)

      nil
    end
  end
end
