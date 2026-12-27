# frozen_string_literal: true

require "digest"

# One "Save and send" from the new-invoice page (/tools/invoices/new): saves
# the draft, issues it (number and PDF) and queues its email through the
# normal send schedule (InvoiceSendJob, InvoiceScheduledSender).
#
# What the person confirmed (customer, email, total and amount due) is what
# gets numbered and emailed, once, or nothing goes out and the answer says why:
# - The page sends one request_key per invoice it is writing, so a double
#   click, a retry or Back finds the same invoice. Requests with the same key
#   wait for each other on a dedicated advisory lock (safe through a pooler).
# - The confirmed customer and total are compared again under the invoice's
#   row lock, before a number is taken (InvoiceArtifactStorageService).
# - The email step takes the invoice's row lock first, then decides: deleted,
#   an email already live or sent (returned as it is), a send the person
#   hasn't seen (reported, never quietly repeated), then the confirmation
#   (customer, total, amount due) checked again, then one new send. Every
#   check about an issued invoice happens under that lock.
# Each step commits on its own: when saving works and sending doesn't, the
# saved invoice stays and the answer says which step stopped.
#
# With draft_only, the same page's "Save as draft": it saves (or updates) the
# draft under the same key and sends nothing, so a later "Save and send" sends
# that draft, not a second invoice. A deleted draft stays deleted.
module InvoiceSaveAndSendActions
  extend ActiveSupport::Concern

  SAVE_AND_SEND_KEY = /\A[A-Za-z0-9-]{16,64}\z/
  ACTIVE_SEND_STATUSES = %w[pending queued sending].freeze
  LIVE_SEND_STATUSES = (ACTIVE_SEND_STATUSES + %w[sent]).freeze
  SAVE_AND_SEND_LOCK_WAIT_SECONDS = 20
  # A failed send is tried again under its own provider key only while the
  # provider still remembers it (InvoiceSendSchedulesController#update).
  SEND_RETRY_WINDOW = 24.hours
  ISSUE_ERRORS = [
    ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique, R2StorageService::UploadError,
    R2StorageService::DownloadError, Prawn::Errors::CannotFit, ArgumentError
  ].freeze

  def save_and_send
    key = save_and_send_key!
    draft_only = ActiveModel::Type::Boolean.new.cast(params[:draft_only])
    unless draft_only
      # Checked before anything is saved or numbered.
      recipients = save_and_send_recipients!
      confirmed = save_and_send_confirmation!
    end

    with_save_and_send_lock(key) do
      invoice = save_and_send_invoice!(key)
      return render_save_and_send_deleted(invoice) if invoice.archived?
      return render json: save_and_send_payload(invoice) if draft_only

      if invoice.draft?
        # A draft has no email yet, so "Nothing was sent" is true here.
        change = save_and_send_change(invoice, confirmed, recipients)
        return render_save_and_send_changed(invoice, change) if change

        begin
          InvoiceArtifactStorageService.new.issue_native!(
            invoice: invoice, actor: current_user,
            confirmed: { total_amount: confirmed[:total], invoice_recipient_id: confirmed[:recipient_id] }
          )
        rescue InvoiceArtifactStorageService::ConfirmationChanged
          invoice = Invoice.find(invoice.id)
          return render_save_and_send_deleted(invoice) if invoice.archived?
          return render_save_and_send_changed(invoice, save_and_send_change(invoice, confirmed, recipients)) if invoice.draft?
          # Issued elsewhere meanwhile: the email step checks it under its lock.
        rescue *ISSUE_ERRORS => e
          return render_save_and_send_issue_failed(invoice, e)
        end
      end

      send_saved_invoice(Invoice.find(invoice.id), recipients, confirmed)
    end
  rescue DedicatedAdvisoryLock::Unavailable
    render json: { error: "This invoice is still being saved from your first click. Wait a moment, then check again." },
           status: :conflict
  rescue ActiveRecord::RecordInvalid => e
    render json: { errors: e.record.errors.full_messages }, status: :unprocessable_entity
  rescue ArgumentError, ActionController::ParameterMissing => e
    render json: { error: e.message }, status: :unprocessable_entity
  rescue ActiveRecord::RecordNotUnique
    render json: { errors: [ "Invoice number has already been taken" ] }, status: :unprocessable_entity
  end

  private

  def save_and_send_key!
    key = params.require(:request_key).to_s
    raise ArgumentError, "This page lost track of the invoice. Reload the page and try again." unless key.match?(SAVE_AND_SEND_KEY)

    key
  end

  # Every address, by the rule the send schedule itself uses.
  def save_and_send_recipients!
    recipients = InvoiceSendSchedule.normalize_recipients(params[:recipients])
    raise ArgumentError, "Enter the email address the invoice goes to." if recipients.empty?

    bad = recipients.find { |email| !email.match?(URI::MailTo::EMAIL_REGEXP) }
    raise ArgumentError, "“#{bad}” doesn't look like an email address. Nothing was saved or sent. Check it and try again." if bad
    raise ArgumentError, "An invoice can go to at most 10 email addresses. Nothing was saved or sent." if recipients.size > 10

    recipients
  end

  def save_and_send_confirmation!
    total = confirmed_money!(params.require(:confirmed_total), "total")
    raise ArgumentError, "An invoice must be more than $0.00 to send." unless total.positive?

    recipient_id = Integer(params[:confirmed_recipient_id].to_s, 10, exception: false)
    raise ArgumentError, "This page lost track of who the invoice is for. Reload the page and try again." unless recipient_id

    amount_due = params[:confirmed_amount_due].presence && confirmed_money!(params[:confirmed_amount_due], "amount due")
    { total: total, recipient_id: recipient_id, amount_due: amount_due || total }
  end

  # Rounded to cents first: a total under half a cent is $0.00.
  def confirmed_money!(raw, label)
    raise ArgumentError, "The confirmed #{label} is missing." unless raw.is_a?(String) || raw.is_a?(Numeric)

    value = BigDecimal(raw.to_s)
    raise ArgumentError, "The confirmed #{label} is not an amount." unless value.finite?

    value.round(2)
  rescue ArgumentError, TypeError => e
    raise e if e.message.start_with?("The confirmed")

    raise ArgumentError, "The confirmed #{label} is not an amount."
  end

  # One lock per book, person and page key, held on a dedicated connection
  # (DedicatedAdvisoryLock) across the separate save, issue and email steps.
  def with_save_and_send_lock(key, &)
    digest = Digest::SHA256.digest("invoice_save_and_send:#{current_finance_book.id}:#{current_user.id}:#{key}")
    DedicatedAdvisoryLock.with_lock(digest[0, 8].unpack1("q>"), wait_seconds: SAVE_AND_SEND_LOCK_WAIT_SECONDS, &)
  end

  # The invoice this page already saved under its key, brought up to date
  # while it is still a draft, or a new draft. A deleted one is returned as it
  # is and never changed.
  def save_and_send_invoice!(key)
    existing = invoice_scope.payroll_visible.where(created_by_id: current_user&.id)
      .where("invoices.source_metadata ->> 'save_and_send_key' = ?", key).order(:id).first
    return existing if existing&.archived?
    return update_save_and_send_draft!(existing) if existing

    invoice = Invoice.new(invoice_attributes)
    invoice.organization_id = current_organization_id
    invoice.finance_book = current_finance_book
    invoice.company = optional_source_company
    invoice.created_by = current_user
    invoice.updated_by = current_user
    invoice.source_metadata = { "save_and_send_key" => key }
    assign_line_items!(invoice)
    Invoice.transaction do
      invoice.save!
      InvoiceEvent.record!(invoice: invoice, event_type: "draft_created", actor: current_user)
    end
    invoice
  end

  def update_save_and_send_draft!(invoice)
    @invoice = invoice
    Invoice.transaction do
      invoice.lock!
      next unless invoice.draft? && !invoice.archived?

      invoice.assign_attributes(invoice_attributes)
      invoice.company = optional_source_company if params[:invoice].key?(:company_id)
      invoice.updated_by = current_user
      assign_line_items!(invoice)
      if invoice.changed_for_autosave?
        invoice.save!
        InvoiceEvent.record!(invoice: invoice, event_type: "draft_updated", actor: current_user)
      end
    end
    Invoice.find(invoice.id)
  end

  # What differs from what the person confirmed, in plain words, or nil.
  def save_and_send_change(invoice, confirmed, recipients)
    if invoice.invoice_recipient_id != confirmed[:recipient_id]
      return "This invoice is now for #{invoice.invoice_recipient&.name}, not the customer you confirmed. " \
             "Nothing was sent. Check who it's for and send again."
    end

    total = BigDecimal(invoice.total_amount.to_s).round(2)
    if total != confirmed[:total]
      return "The total is now #{save_and_send_money(total)}, not the #{save_and_send_money(confirmed[:total])} you confirmed. " \
             "Nothing was sent. Check the invoice and send again."
    end

    if invoice.draft?
      on_file = InvoiceSendSchedule.normalize_recipients(invoice.invoice_recipient&.email)
      unless same_recipients?(on_file, recipients)
        now = on_file.any? ? "is now #{on_file.join(', ')}" : "was removed"
        return "#{invoice.invoice_recipient&.name}'s email #{now}, not the #{recipients.join(', ')} you confirmed. " \
               "Nothing was sent. Check the email and send again."
      end
      return nil
    end

    # An issued invoice that can't be emailed any more is answered by the send step.
    return nil if save_and_send_unsendable(invoice)

    due = BigDecimal(invoice.balance_due.to_s).round(2)
    return nil if due == confirmed[:amount_due]

    "Invoice #{invoice.display_number} is #{save_and_send_money(total)}, and #{save_and_send_money(total - due)} is already paid or credited, " \
      "so the email will say #{save_and_send_money(due)} is due. Nothing was sent. Check the amounts and send again."
  end

  def render_save_and_send_changed(invoice, change)
    render json: save_and_send_payload(invoice).merge(
      step: "confirm",
      error: change || "This invoice changed after you confirmed it. Nothing was sent. Check it and send again."
    ), status: :conflict
  end

  def render_save_and_send_deleted(invoice)
    render json: {
      saved: false,
      step: "deleted",
      invoice: InvoicePayloadBuilder.call(invoice, detailed: true),
      send_schedule: nil,
      error: deleted_message(invoice)
    }, status: :gone
  end

  # Nothing more goes out for a deleted invoice; what went before is said as it was.
  def deleted_message(invoice)
    again = "Start another invoice to bill again."
    return "This invoice was deleted in Invoices, so nothing was saved or sent. #{again}" if invoice.draft?

    number = invoice.display_number
    latest = InvoiceSendSchedule.where(invoice_id: invoice.id, finance_book_id: current_finance_book.id).order(:id).last
    to = latest&.recipients&.join(", ")
    case latest&.status
    when "sent"
      "Invoice #{number} was deleted in Invoices. It was already emailed to #{to}. Nothing more was sent. #{again}"
    when "sending"
      "Invoice #{number} was deleted in Invoices while its email to #{to} was being sent, so that email may have gone. " \
        "Nothing more was sent. #{again}"
    when "pending", "queued"
      "Invoice #{number} was deleted in Invoices, so its waiting email to #{to} won't be sent. #{again}"
    else
      "Invoice #{number} was deleted in Invoices, so it wasn't emailed. #{again}"
    end
  end

  def render_save_and_send_issue_failed(invoice, error)
    Rails.logger.warn("Invoice save and send: issue failed for invoice #{invoice.id}: #{error.class}: #{error.message}")
    reason = error.is_a?(ActiveRecord::RecordInvalid) ? error.record.errors.full_messages.to_sentence.presence : nil
    reason = "That invoice number is already used" if error.is_a?(ActiveRecord::RecordNotUnique)
    render json: save_and_send_payload(Invoice.find(invoice.id)).merge(
      step: "issue",
      error: "Saved as a draft, but the invoice PDF couldn't be made, so nothing was sent." \
             "#{reason ? " #{reason}." : ''} Send again to try once more."
    ), status: :unprocessable_entity
  end

  # The invoice is saved and numbered by now; every answer says so.
  def send_saved_invoice(invoice, recipients, confirmed)
    outcome = ensure_invoice_email!(invoice, recipients, confirmed)
    current = Invoice.find(invoice.id)
    return render_save_and_send_deleted(current) if outcome[:deleted]
    return render_save_and_send_changed(current, outcome[:change]) if outcome[:change]

    payload = save_and_send_payload(current, outcome[:schedule])
    payload[:notice] = outcome[:notice] if outcome[:notice]
    return render json: payload unless outcome[:error]

    render json: payload.merge(step: "email", error: outcome[:error]), status: outcome[:status] || :unprocessable_entity
  rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique, ArgumentError => e
    Rails.logger.warn("Invoice save and send: email step failed for invoice #{invoice.id}: #{e.class}: #{e.message}")
    reason = e.is_a?(ActiveRecord::RecordInvalid) ? e.record.errors.full_messages.to_sentence.presence : nil
    current = Invoice.find(invoice.id)
    render json: save_and_send_payload(current).merge(
      step: "email",
      error: "Invoice #{current.display_number} is saved and numbered, but its email couldn't be queued, so it wasn't sent." \
             "#{reason ? " #{reason}." : ''} Send again to try once more."
    ), status: :unprocessable_entity
  end

  # Under the invoice's row lock (taken first, as on every path that emails an
  # invoice), in this order:
  # - deleted: nothing goes out.
  # - its newest send is pending, queued, sending or sent: that one is kept and
  #   answered as it is; never a second.
  # - failed or cancelled since the person last looked (seen_send_id): told,
  #   not repeated. Sending again is a new, confirmed choice.
  # - what was confirmed (customer, total, amount due) is checked again.
  # - failed, seen, same address: tried again under its own provider key
  #   while the provider still remembers it.
  # - otherwise (none yet, cancelled and seen, or a corrected address): a new send.
  def ensure_invoice_email!(invoice, recipients, confirmed)
    seen = params[:seen_send_id].presence&.to_i
    to_enqueue = nil
    outcome = Invoice.transaction do
      locked = Invoice.lock.find(invoice.id)
      next { deleted: true } if locked.archived?

      latest = InvoiceSendSchedule.where(invoice_id: locked.id, finance_book_id: current_finance_book.id).order(:id).last
      next { schedule: latest, notice: other_address_notice(locked, latest, recipients) } if latest&.status.in?(LIVE_SEND_STATUSES)
      next { schedule: latest, error: stopped_send_message(locked, latest), status: :conflict } if latest && latest.id != seen

      change = save_and_send_change(locked, confirmed, recipients)
      next { change: change } if change

      problem = save_and_send_unsendable(locked)
      next { schedule: latest, error: problem } if problem

      if latest&.status == "failed" && same_recipients?(latest.recipients, recipients)
        next { schedule: latest, error: expired_send_message(locked, latest) } unless send_retryable?(latest)

        latest.update!(status: "pending", last_error: nil)
        InvoiceEvent.record!(invoice: locked, event_type: "email_retry_requested", actor: current_user,
                             metadata: { send_schedule_id: latest.id })
        to_enqueue = latest
        next { schedule: latest }
      end

      send_at = Time.current
      row = InvoiceSendSchedule.create!(organization: locked.organization, finance_book: current_finance_book,
                                        invoice: locked, created_by: current_user, recipients: recipients, send_at: send_at)
      InvoiceEvent.record!(invoice: locked, event_type: "email_scheduled", actor: current_user,
                           metadata: { send_schedule_id: row.id, send_at: send_at.iso8601, recipients: recipients })
      to_enqueue = row
      { schedule: row }
    end
    enqueue_invoice_email(to_enqueue) if to_enqueue
    outcome
  end

  def save_and_send_unsendable(invoice)
    number = invoice.display_number
    return "Invoice #{number} was voided, so it can't be emailed." if invoice.voided?
    return "Invoice #{number} is already paid in full, so there's nothing to email." if invoice.issued? && !invoice.balance_due.positive?
    return "Invoice #{number} can't be emailed while it's #{invoice.status}." unless invoice.open?
    return nil if invoice.primary_artifact&.content_type == "application/pdf"

    "Invoice #{number} has no PDF yet, so it can't be emailed. Open it in Invoices to make the PDF."
  end

  # What happened to a send the person hasn't seen, and what they can do now.
  # "Press Send again" only while sending again can work.
  def stopped_send_message(invoice, schedule)
    number = invoice.display_number
    to = schedule.recipients.join(", ")
    unsendable = save_and_send_unsendable(invoice)
    if schedule.status == "cancelled"
      return "The email for invoice #{number} to #{to} was cancelled, so nothing was sent. " +
             (unsendable || "To send it now, press Send again and confirm.")
    end

    what = failed_send_sentence(number, schedule)
    return "#{what} #{unsendable}" if unsendable

    "#{what} " + (send_retryable?(schedule) ? retry_advice(schedule) : expired_send_advice)
  end

  def expired_send_message(invoice, schedule)
    "#{failed_send_sentence(invoice.display_number, schedule)} #{expired_send_advice}"
  end

  # A send that stopped after the email service had it may have gone out.
  def failed_send_sentence(number, schedule)
    to = schedule.recipients.join(", ")
    if schedule.delivery_unknown?
      "It isn't known whether invoice #{number}'s email to #{to} went out: the email service didn't confirm it."
    else
      "Invoice #{number}'s email to #{to} didn't go: #{plain_send_error(schedule.last_error)}"
    end
  end

  def retry_advice(schedule)
    return "Press Send again to try once more." unless schedule.delivery_unknown?

    "Press Send again to try once more: if it did go, the email service won't send it twice."
  end

  def expired_send_advice
    "It failed more than a day ago, so it can't be tried again from here. Check with the customer whether it arrived, " \
      "or send it to a corrected address."
  end

  def other_address_notice(invoice, schedule, recipients)
    return nil if same_recipients?(schedule.recipients, recipients)

    to = schedule.recipients.join(", ")
    asked = recipients.join(", ")
    if schedule.status == "sent"
      "Invoice #{invoice.display_number} was already emailed to #{to}, so it wasn't sent again to #{asked}."
    else
      "Invoice #{invoice.display_number}'s email is already going to #{to}, so it isn't going to #{asked} as well."
    end
  end

  def send_retryable?(schedule)
    schedule.first_claimed_at.nil? || schedule.first_claimed_at > SEND_RETRY_WINDOW.ago
  end

  def same_recipients?(left, right)
    Array(left).map { |email| email.to_s.downcase }.sort == Array(right).map { |email| email.to_s.downcase }.sort
  end

  # The provider's reason without the code's error class ("ArgumentError: ...").
  def plain_send_error(value)
    text = value.to_s.sub(/\A[A-Z][A-Za-z:]*(Error|Exception):\s*/, "").strip
    text = "The invoice was no longer open with an amount due." if text == "Invoice is no longer unpaid and open"
    text = text.presence || "The email service didn't say why."
    text = "#{text[0].upcase}#{text[1..]}"
    text.end_with?(".", "!", "?") ? text : "#{text}."
  end

  # The pending schedule is durable; the minute dispatcher picks it up if the
  # queue is down.
  def enqueue_invoice_email(schedule)
    InvoiceSendJob.perform_later(schedule.id)
  rescue StandardError => e
    Rails.logger.error("Save and send enqueue failed for schedule #{schedule.id}: #{e.class}: #{e.message}")
  end

  def save_and_send_payload(invoice, schedule = :latest)
    schedule = InvoiceSendSchedule.where(invoice_id: invoice.id, finance_book_id: current_finance_book.id).order(:id).last if schedule == :latest
    {
      saved: true,
      invoice: InvoicePayloadBuilder.call(invoice, detailed: true),
      send_schedule: schedule && schedule.as_json(only: %i[id organization_id invoice_id recipients send_at status attempts
                                                           provider_reference last_error claimed_at first_claimed_at sent_at
                                                           created_at]).merge("delivery_unknown" => schedule.delivery_unknown?)
    }
  end

  def save_and_send_money(value)
    ActiveSupport::NumberHelper.number_to_currency(value)
  end
end
