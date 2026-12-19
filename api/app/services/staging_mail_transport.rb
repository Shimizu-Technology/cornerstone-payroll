# frozen_string_literal: true

class StagingMailTransport
  SUPPRESSED = { "id" => nil, "suppressed" => true }.freeze

  # Whether mail can leave this process: staging's contained Resend, a local
  # copy's capture files, or a configured Resend key.
  def self.available?
    return false if RehearsalDeployment.rehearsal?

    StagingOutboundPolicy.staging? || LocalDeployment.local? || ENV["RESEND_API_KEY"].present?
  end

  def self.deliver(payload = nil, options: {}, **attributes)
    # A rehearsal sends no mail at all.
    return SUPPRESSED.dup if RehearsalDeployment.rehearsal?

    payload ||= attributes
    return deliver_locally(payload, options) if LocalDeployment.local?

    # Inside DemoOutbound.scoped, only allow-listed recipients remain.
    payload = DemoOutbound.filter_payload(payload)
    return SUPPRESSED.dup if payload.nil?

    filtered = StagingOutboundPolicy.mail_payload(payload)
    if StagingOutboundPolicy.staging? && filtered.nil?
      Rails.logger.info("[STAGING] captured email; recipient/body/subject/attachments redacted")
      return { "id" => "staging-captured", "staging_captured" => true, "staging_recipients" => [] }
    end

    previous = Thread.current[:staging_mail_transport]
    Thread.current[:staging_mail_transport] = true
    response = options.empty? ? Resend::Emails.send(filtered) : Resend::Emails.send(filtered, options: options)
    return response unless StagingOutboundPolicy.staging?
    response.merge("staging_captured" => false, "staging_recipients" => Array(filtered[:to]))
  ensure
    Thread.current[:staging_mail_transport] = previous
  end

  # A local production copy filters and captures as above, inside one message
  # of its mail decision log, so the transport's own refusals and the capture
  # share a message_id.
  def self.deliver_locally(payload, options)
    LocalDeployment::MailEvents.message(channel: "mail_transport") do
      filtered = DemoOutbound.filter_payload(payload)
      next SUPPRESSED.dup if filtered.nil?

      LocalDeployment.capture_mail!(filtered, options: options)
    end
  end
end
