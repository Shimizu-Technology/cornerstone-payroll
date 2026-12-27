# frozen_string_literal: true

require "cgi"
require "mail"

# Sends one queued invoice email. InvoiceEmailState decides, under the
# invoice's row lock and then the send's (the order every path uses), whether
# it goes and with what words. The send lock (DedicatedAdvisoryLock) is held
# for the whole send, so the provider call needs no row lock or open
# transaction, and recovery (InvoiceSendDispatchJob) can tell a live worker
# from a dead one.
class InvoiceScheduledSender
  def self.send!(id)
    new(InvoiceSendSchedule.find(id)).send!
  end

  def initialize(schedule)
    @schedule = schedule
    @attempt = nil
    @handed_over = false
  end

  def send!
    InvoiceSendSchedule.with_active_send_lock(schedule.id) do
      text = claim
      deliver(*text) if text
    rescue StandardError => e
      record_failure(e)
      raise
    end
  end

  private

  attr_reader :schedule

  def claim
    Invoice.transaction do
      state = InvoiceEmailState.lock(schedule.invoice_id)
      schedule.lock!
      text = state.claim!(schedule)
      next nil unless text

      profile = state.invoice.invoice_billing_profile
      reply_to = profile.email if profile.email.present? && profile.email.match?(URI::MailTo::EMAIL_REGEXP)
      schedule.update!(status: "sending", attempts: schedule.attempts + 1, claimed_at: Time.current,
                       sender_email: schedule.sender_email.presence || ENV["INVOICE_MAILER_FROM_EMAIL"].presence,
                       reply_to_email: schedule.attempts.zero? ? reply_to : schedule.reply_to_email)
      @attempt = schedule.attempts
      text
    end
  end

  def deliver(subject, body)
    invoice = schedule.invoice
    artifact = invoice.primary_artifact
    raise ArgumentError, "An issued PDF is required before sending" unless artifact&.content_type == "application/pdf"
    raise ArgumentError, "Invoice sender email is not configured" if !StagingMailTransport.available? || schedule.sender_email.blank?

    bytes = InvoiceArtifactStorageService.new.download(artifact)
    raise ArgumentError, "Invoice artifact is unavailable" if bytes.nil?

    # From here the email service may have it. The words and the moment it was
    # first handed over are saved first, so a stop from here on says it may
    # have gone, and a repeat sends exactly these words under the same key.
    # If recovery took this send meanwhile, nothing goes.
    handed = InvoiceSendSchedule.where(id: schedule.id, status: "sending", attempts: @attempt)
                                .update_all(rendered_subject: subject, rendered_body: body,
                                            first_claimed_at: schedule.first_claimed_at || Time.current, updated_at: Time.current)
    return if handed.zero?

    @handed_over = true
    message = {
      from: schedule.sender_email,
      to: schedule.recipients,
      subject: subject,
      text: body,
      html: "<p>#{CGI.escapeHTML(body).gsub("\n", '<br>')}</p>",
      attachments: [ { filename: artifact.filename, content: bytes.bytes } ]
    }
    message[:reply_to] = schedule.reply_to_email if schedule.reply_to_email.present?
    response = StagingMailTransport.deliver(message, options: { idempotency_key: "invoice-send-#{schedule.id}" })
    reference = response[:id] || response["id"]
    raise "Invoice email provider did not return a message ID" if reference.blank?

    record_delivery(response, reference, artifact)
  end

  # The email service took it: record that, even when recovery marked the send
  # interrupted meanwhile (a slow worker), unless it is already recorded.
  def record_delivery(response, reference, artifact)
    Invoice.transaction do
      invoice = Invoice.lock.find(schedule.invoice_id)
      schedule.lock!
      next if schedule.status == "sent"

      if response["staging_captured"]
        InvoiceEvent.record!(invoice: invoice, event_type: "staging_mail_captured", actor: schedule.created_by,
                             metadata: { send_schedule_id: schedule.id, recipient_count: schedule.recipients.size })
        schedule.update!(status: "cancelled", provider_reference: reference, last_error: "STAGING capture only; no email was sent")
        next
      end

      sent_at = Time.current
      recipients = StagingOutboundPolicy.staging? ? response.fetch("staging_recipients") : schedule.recipients
      recipients.each do |recipient|
        delivery = invoice.deliveries.create!(
          organization: invoice.organization,
          invoice_artifact: artifact,
          channel: "email",
          recipient: recipient,
          delivered_at: sent_at,
          provider_reference: reference,
          email_subject: schedule.rendered_subject,
          email_body: schedule.rendered_body,
          notes: "Accepted by email provider; delivery to inbox is not confirmed",
          recorded_by: schedule.created_by
        )
        InvoiceEvent.record!(invoice: invoice, event_type: "delivery_recorded", actor: schedule.created_by,
                             occurred_at: sent_at, metadata: { delivery_id: delivery.id, send_schedule_id: schedule.id,
                                                               recipient: recipient, provider_reference: reference })
      end
      # The provider has accepted the email. Record it without revalidating
      # the whole invoice, so an unrelated validation can't roll back the
      # delivery record.
      invoice.update_columns(sent_at: sent_at, updated_at: Time.current) if invoice.sent_at.blank?
      schedule.update!(status: "sent", sent_at: sent_at, provider_reference: reference, last_error: nil)
    end
  end

  # Only this worker's own attempt (or a claim that failed before it was
  # made) is marked failed. Whether it may have gone follows from
  # first_claimed_at, so the reason only says what happened.
  def record_failure(error)
    schedule.restore_attributes
    Invoice.transaction do
      Invoice.lock.find(schedule.invoice_id)
      schedule.lock!
      mine = @attempt ? schedule.status == "sending" && schedule.attempts == @attempt : schedule.status.in?(%w[pending queued])
      next unless mine

      reason = "#{error.class}: #{error.message}"
      reason = "#{InvoiceSendSchedule::UNCONFIRMED_ERROR}, so it may have been sent (#{reason})" if @handed_over
      schedule.update_columns(status: "failed", last_error: reason.truncate(500), updated_at: Time.current)
    end
  end
end
