# frozen_string_literal: true

# What has happened to an invoice's email, and whether another may be queued.
#
# Every path that queues, retries or sends an invoice email asks this class,
# under the invoice's row lock (taken first, then any send's row): save and
# send on /tools/invoices/new (InvoiceSaveAndSendActions), Send email and
# Retry send on the Invoices page (InvoiceSendSchedulesController), and the
# sender when it claims a send (InvoiceScheduledSender).
#
# It reads all of the invoice's sends, never only the newest:
# - pending, queued or sending: that one stands, and nothing else is queued.
# - sent: save and send never sends another. The Invoices page still may, on
#   purpose, as it always could.
# - stopped before the email service had it (first_claimed_at is blank):
#   sending again renders the invoice's email for the amount due now. Words
#   written in the Invoices send panel are kept, but refused once the amount
#   due has changed since they were written.
# - stopped after the email service had it (first_claimed_at is set): it
#   isn't known whether it went. The only repeat is the same message under the
#   same provider key, within the provider's window, and only while nothing
#   about it changed. Anything else is a new email, which save and send makes
#   only when the person confirmed it knowing the first one may have gone.
#
# #sentence says in plain words what happened to the invoice's email, from
# all of its sends; every answer about it (deleted, stopped, expired, replayed
# and the page after a reload) uses it.
class InvoiceEmailState
  ACTIVE = %w[pending queued sending].freeze
  # The email service remembers a provider key (invoice-send-<id>) this long.
  RETRY_WINDOW = 24.hours
  SENDER_SETUP_ERROR = "Invoice sender email is not configured"
  TEXT_EVENTS = %w[email_scheduled email_schedule_updated].freeze

  # kind: deleted, stopped, unsendable, active, acknowledge, changed or state.
  class Refused < StandardError
    attr_reader :kind

    def initialize(message, kind)
      super(message)
      @kind = kind
    end
  end

  # Call inside a transaction: takes the invoice's row lock first.
  def self.lock(invoice_id)
    new(Invoice.lock.find(invoice_id))
  end

  # Why an issued invoice can't be emailed now, or nil.
  def self.unsendable_reason(invoice)
    number = invoice.display_number
    return "Invoice #{number} was voided, so it can't be emailed." if invoice.voided?
    return "Invoice #{number} is already paid in full, so there's nothing to email." if invoice.issued? && !invoice.balance_due.positive?
    return "Invoice #{number} can't be emailed while it's #{invoice.status}." unless invoice.open?
    return nil if invoice.primary_artifact&.content_type == "application/pdf"

    "Invoice #{number} has no PDF yet, so it can't be emailed. Open it in Invoices to make the PDF."
  end

  attr_reader :invoice, :sends

  def initialize(invoice)
    @invoice = invoice
    @sends = InvoiceSendSchedule.where(invoice_id: invoice.id).order(:id).to_a
  end

  def active = sends.reverse.find { |send| send.status.in?(ACTIVE) }
  def last_sent = sends.reverse.find { |send| send.status == "sent" }
  def latest = sends.last

  # The newest send that may have gone out unrecorded, unless one went after it.
  def unknown
    found = sends.reverse.find { |send| send.status == "sent" || send.delivery_unknown? }
    found unless found&.status == "sent"
  end

  # The newest send, when it stopped and nothing is waiting.
  def stopped
    latest if latest && !active && latest.status.in?(%w[failed cancelled])
  end

  def unsendable_reason
    @unsendable_reason ||= invoice.draft? ? nil : self.class.unsendable_reason(invoice)
  end

  # Nothing more can go: deleted, or an issued invoice that can't be emailed.
  def closed? = invoice.archived? || unsendable_reason.present?

  # ---- what the person sees ------------------------------------------------

  def sentence
    return "This invoice was deleted in Invoices, so nothing was saved or sent. Start another invoice to bill again." if invoice.archived? && invoice.draft?
    return "Saved as a draft. It's in your invoice list; nothing was sent. You can keep editing here and send it when you're ready." if invoice.draft?
    return "Invoice #{number} was deleted in Invoices, so it wasn't emailed. Nothing more will be sent." if invoice.archived? && sends.empty?

    [ *history, now_sentence ].compact.join(" ")
  end

  # send (a new email, confirmed first), send_again (the stopped one again) or none.
  def next_action
    return "none" if invoice.archived?
    return "send" if invoice.draft?
    return "none" if unsendable_reason || active || last_sent || sender_setup_pending?
    return "send" unless latest
    return "send_again" if latest.status == "cancelled"

    repeatable?(latest) ? "send_again" : "send"
  end

  # Send again repeats the stopped send itself, under its own provider key.
  def repeat? = next_action == "send_again" && latest&.status == "failed"

  # Said in the confirmation of any new email while an earlier one may have gone.
  def confirm_note
    send = unknown
    return nil unless send && !closed?

    "It isn't known whether the earlier email to #{to(send)} went out. If it did, the customer gets this one as well."
  end

  # Where the next email goes unless the person corrects it.
  def send_to
    return latest.recipients if next_action == "send_again"

    on_file = InvoiceSendSchedule.normalize_recipients(invoice.invoice_recipient&.email)
    on_file.presence || latest&.recipients || []
  end

  def tone
    return "warning" if closed?
    return "info" if active || invoice.draft?
    return "success" if last_sent && !stopped
    return "warning" if latest&.status == "cancelled"
    return "error" if latest

    "info"
  end

  def to_h
    {
      sentence: sentence,
      tone: tone,
      next_action: next_action,
      repeat: repeat?,
      confirm_note: confirm_note,
      send_to: send_to,
      seen_send_id: latest&.id,
      deleted: invoice.archived?,
      sending: active.present? && !closed? && !waiting?(active)
    }
  end

  # ---- decisions -----------------------------------------------------------

  # Save and send, before its confirmation is checked again: a live or sent
  # email is the answer (never a second); a deleted invoice or a stopped send
  # the person hasn't seen is told, not repeated.
  def existing_for_page(recipients:, seen_send_id:)
    raise Refused.new(sentence, :deleted) if invoice.archived?
    if (live = active || last_sent)
      return { schedule: live, notice: other_address_notice(live, recipients) }
    end
    raise Refused.new(sentence, :stopped) if latest && latest.id != seen_send_id

    nil
  end

  # Save and send, once the confirmation still holds: the stopped send again
  # when that is safe, otherwise one new email.
  def queue_from_page!(recipients:, acknowledged:, actor:, finance_book:)
    raise Refused.new(sentence, :unsendable) if unsendable_reason

    send = latest
    if send&.status == "failed" && same_recipients?(send.recipients, recipients) && repeatable?(send)
      retry!(send, actor: actor)
      return send
    end
    raise Refused.new(acknowledge_message, :acknowledge) if unknown && !acknowledged

    create!(recipients: recipients, actor: actor, finance_book: finance_book)
  end

  # The Invoices page's Send email. It may send again after a sent email, on
  # purpose, as it always could; never while another is waiting.
  def queue_from_invoices!(recipients:, send_at:, subject:, body:, actor:, finance_book:)
    refuse_for_invoices!
    raise Refused.new(active_message(active), :active) if active

    create!(recipients: recipients, actor: actor, finance_book: finance_book, send_at: send_at, subject: subject, body: body)
  end

  # The Invoices page's Retry send.
  def retry_from_invoices!(schedule, actor:)
    raise Refused.new("Only failed invoice emails can be retried", :state) unless schedule.status == "failed"
    if handed_over?(schedule) && !within_window?(schedule)
      raise Refused.new("The provider idempotency window has expired; verify delivery and create a new schedule", :changed)
    end

    refuse_for_invoices!
    other = active
    raise Refused.new(active_message(other), :active) if other && other.id != schedule.id
    raise Refused.new(changed_message(schedule), :changed) unless repeatable?(schedule)

    retry!(schedule, actor: actor)
  end

  # The sender, with the invoice's then the send's row locked. Returns the
  # subject and body to hand over, or nil when it doesn't go (and records why).
  def claim!(schedule)
    return nil unless schedule.status.in?(%w[pending queued]) && schedule.send_at <= Time.current

    # Never email a Tax Practice invoice (#976); the database refuses such a
    # schedule, so this only stops one that predates the guard.
    return stop!(schedule, "cancelled", "Tax Practice invoices are never emailed on a schedule") if invoice.tax_practice_restricted?
    return stop!(schedule, "cancelled", "Invoice was deleted") if invoice.archived?
    return stop!(schedule, "cancelled", "Invoice is no longer unpaid and open") unless invoice.open? && invoice.balance_due.positive?

    text_for(schedule)
  rescue Refused => e
    stop!(schedule, "failed", e.message)
  end

  # Metadata recorded when the send panel writes or changes a send's words:
  # the amount due they were written for.
  def written_metadata(schedule)
    { text_amount_due: (format("%.2f", due_now) if schedule.rendered_subject.present? || schedule.rendered_body.present?) }
  end

  # The same after a pending send is changed. Call it once the change is saved.
  # The amount due usually stands in the message, so words count as written for
  # today's amount only when the message itself is new. With the message left
  # blank (it is then made at sending), the subject has to be new, or blank too.
  # Anything else, such as a new time or address, keeps the amount the words
  # were written for, and the sender still refuses them once that changed.
  def rewritten_metadata(schedule)
    rewritten = if schedule.rendered_body.present?
                  schedule.saved_change_to_rendered_body?
    else
      schedule.saved_change_to_rendered_subject? || schedule.rendered_subject.blank?
    end
    rewritten ? written_metadata(schedule) : {}
  end

  private

  # Scheduled for later, so nothing is going out yet.
  def waiting?(send) = send.status == "pending" && send.send_at > Time.current
  def number = invoice.display_number
  def to(send) = send.recipients.join(", ")
  def due_now = BigDecimal(invoice.balance_due.to_s).round(2)
  def money(value) = ActiveSupport::NumberHelper.number_to_currency(value)

  def history
    lines = []
    lines << "Invoice #{number} was deleted in Invoices." if invoice.archived?
    if (send = last_sent)
      lines << "Invoice #{number} was emailed to #{to(send)}."
    end
    if (send = unknown)
      lines << "It isn't known whether invoice #{number}'s email to #{to(send)} went out: the email service didn't confirm it."
    end
    if (send = stopped) && !send.delivery_unknown?
      lines << if send.status == "cancelled"
                 "The email for invoice #{number} to #{to(send)} was cancelled, so it wasn't sent."
      else
                 "Invoice #{number}'s email to #{to(send)} didn't go: #{plain_error(send.last_error)}"
      end
    end
    if (send = active)
      lines << active_line(send)
    end
    lines << "Invoice #{number} is saved and numbered, but it hasn't been emailed." if sends.empty?
    lines
  end

  def active_line(send)
    if closed?
      return "Its email to #{to(send)} was already being sent, so it may have gone." if send.status == "sending"

      return "Its waiting email to #{to(send)} won't be sent."
    end
    if waiting?(send)
      return "Invoice #{number}'s email to #{to(send)} is waiting to go on " \
             "#{send.send_at.in_time_zone('Pacific/Guam').strftime('%b %-d at %-l:%M %p')}."
    end

    "Invoice #{number} is being emailed to #{to(send)}."
  end

  def now_sentence
    return "Nothing more will be sent." if invoice.archived?
    return unsendable_reason if unsendable_reason
    return nil if active || last_sent
    if sender_setup_pending?
      return "Ask Shimizu Technology to set up invoice email at support@shimizu-technology.com. Once it’s set up, reopen this invoice to send it."
    end

    case next_action
    when "send_again"
      return "To send it now, press Send again and confirm." if latest.status == "cancelled"
      return "Press Send again to try once more: if it did go, the email service won't send it twice." if latest.delivery_unknown?

      "Press Send again to try once more; it won't make a second invoice."
    when "send"
      return "To email it, press Send and confirm." unless latest
      return "Check with the customer whether it arrived. To send a new email anyway, press Send and confirm." if unknown

      "To send it with the standard message for #{money(due_now)}, press Send and confirm."
    end
  end

  def sender_setup_pending?
    return false unless stopped&.status == "failed" && plain_error(stopped.last_error) == "#{SENDER_SETUP_ERROR}."

    !StagingMailTransport.available? || (stopped.sender_email.blank? && ENV["INVOICE_MAILER_FROM_EMAIL"].blank?)
  end

  def acknowledge_message
    "It isn't known whether invoice #{number}'s email to #{to(unknown)} went out: the email service didn't confirm it. " \
      "Check with the customer whether it arrived. If you send a new email and the first did go, they get both."
  end

  def other_address_notice(send, recipients)
    return nil if same_recipients?(send.recipients, recipients)

    asked = recipients.join(", ")
    if send.status == "sent"
      "Invoice #{number} was already emailed to #{to(send)}, so it wasn't sent again to #{asked}."
    else
      "Invoice #{number}'s email is already going to #{to(send)}, so it isn't going to #{asked} as well."
    end
  end

  def active_message(send)
    if waiting?(send)
      "Invoice #{number} already has an email waiting to go to #{to(send)} on " \
        "#{send.send_at.in_time_zone('Pacific/Guam').strftime('%b %-d at %-l:%M %p')}. Change or cancel that one instead."
    else
      "Invoice #{number} is already being emailed to #{to(send)}. Wait for that email to finish before sending another."
    end
  end

  def refuse_for_invoices!
    raise Refused.new(sentence, :deleted) if invoice.archived?
    raise Refused.new("Only unpaid open invoices can be scheduled for email", :unsendable) unless invoice.open? && invoice.balance_due.positive?
    raise Refused.new("An issued PDF is required", :unsendable) unless invoice.primary_artifact&.content_type == "application/pdf"
  end

  # ---- the message itself --------------------------------------------------

  def handed_over?(send) = send.first_claimed_at.present?
  def within_window?(send) = send.first_claimed_at > RETRY_WINDOW.ago

  # Words written in the send panel and not yet handed over.
  def written?(send)
    !handed_over?(send) && (send.rendered_subject.present? || send.rendered_body.present?)
  end

  # May this stopped send go again as it is?
  def repeatable?(send)
    return within_window?(send) && same_message?(send) if handed_over?(send)

    !written?(send) || written_amount_current?(send)
  end

  # The subject and body to hand over now, or Refused.
  def text_for(send)
    if handed_over?(send)
      raise Refused.new(changed_message(send), :changed) unless repeatable?(send)

      return [ send.rendered_subject, send.rendered_body ]
    end

    content = InvoiceEmailContent.for(invoice)
    if written?(send)
      raise Refused.new(changed_message(send), :changed) unless written_amount_current?(send)

      return [ send.rendered_subject.presence || content[:subject], send.rendered_body.presence || content[:body] ]
    end
    [ content[:subject], content[:body] ]
  end

  # The message handed over is still true: the words written in the panel
  # for the same amount due, or the invoice's own email unchanged.
  def same_message?(send)
    written = written_amount(send)
    return written == due_now if written.is_a?(BigDecimal)

    content = InvoiceEmailContent.for(invoice)
    send.rendered_subject == content[:subject] && send.rendered_body == content[:body]
  end

  # Words written before the amount was recorded with them (older sends) are
  # trusted only while nothing has been paid or credited.
  def written_amount_current?(send)
    written = written_amount(send)
    return written == due_now if written.is_a?(BigDecimal)

    due_now == BigDecimal(invoice.total_amount.to_s).round(2)
  end

  # The amount due the panel's words were written for; :none when the newest
  # record says the invoice's own email was used; nil when nothing says.
  def written_amount(send)
    event = InvoiceEvent.where(invoice_id: invoice.id, event_type: TEXT_EVENTS)
                        .where("metadata ->> 'send_schedule_id' = ?", send.id.to_s)
                        .where("jsonb_exists(metadata, 'text_amount_due')").order(:id).last
    return nil unless event

    value = event.metadata["text_amount_due"]
    value.nil? ? :none : BigDecimal(value.to_s).round(2)
  end

  def changed_message(send)
    if handed_over?(send)
      why = within_window?(send) ? "Its amount due or message has changed since," : "That was more than a day ago,"
      return "It isn't known whether invoice #{number}'s email to #{to(send)} went out: the email service didn't confirm it. " \
             "#{why} so it wasn't sent again by itself. Check with the customer whether it arrived."
    end

    written = written_amount(send)
    was = written.is_a?(BigDecimal) ? "when #{money(written)} was due" : "before a payment or credit was recorded"
    "The message was written #{was}; #{money(due_now)} is due now. Check the message and send it again."
  end

  def retry!(send, actor:)
    send.update!(status: "pending", last_error: nil)
    InvoiceEvent.record!(invoice: invoice, event_type: "email_retry_requested", actor: actor, metadata: { send_schedule_id: send.id })
    send
  end

  def create!(recipients:, actor:, finance_book:, send_at: Time.current, subject: nil, body: nil)
    row = InvoiceSendSchedule.create!(organization: invoice.organization, finance_book: finance_book, invoice: invoice,
                                      created_by: actor, recipients: recipients, send_at: send_at,
                                      rendered_subject: subject, rendered_body: body)
    metadata = { send_schedule_id: row.id, send_at: send_at.iso8601, recipients: recipients, subject: row.rendered_subject }.compact
    InvoiceEvent.record!(invoice: invoice, event_type: "email_scheduled", actor: actor, metadata: metadata.merge(written_metadata(row)))
    @sends << row
    row
  end

  def stop!(send, status, reason)
    send.update_columns(status: status, last_error: reason.truncate(500), updated_at: Time.current)
    nil
  end

  def same_recipients?(left, right)
    Array(left).map { |email| email.to_s.downcase }.sort == Array(right).map { |email| email.to_s.downcase }.sort
  end

  # The provider's reason without the code's error class ("ArgumentError: ...").
  def plain_error(value)
    text = value.to_s.sub(/\A[A-Z][A-Za-z:]*(Error|Exception):\s*/, "").strip
    text = "The invoice was no longer open with an amount due." if text == "Invoice is no longer unpaid and open"
    text = text.presence || "The email service didn't say why."
    text = "#{text[0].upcase}#{text[1..]}"
    text.end_with?(".", "!", "?") ? text : "#{text}."
  end
end
