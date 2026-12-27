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
# - The email step takes the invoice's row lock first and asks
#   InvoiceEmailState, the one place that decides whether an invoice's email
#   may be queued: deleted, an email already live or sent (returned as it
#   is), a send the person hasn't seen (told, never quietly repeated), then
#   the confirmation (customer, total, amount due) checked again, then the
#   stopped send again when that is safe, or one new email.
# - Every answer carries email_state: what happened to the invoice's email in
#   one sentence, and what can be done next. The page draws from it, and asks
#   for it again after a reload (save_and_send_state).
# Each step commits on its own: when saving works and sending doesn't, the
# saved invoice stays and the answer says which step stopped.
#
# With draft_only, the same page's "Save as draft": it saves (or updates) the
# draft under the same key and sends nothing, so a later "Save and send" sends
# that draft, not a second invoice. A deleted draft stays deleted.
module InvoiceSaveAndSendActions
  extend ActiveSupport::Concern

  SAVE_AND_SEND_KEY = /\A[A-Za-z0-9-]{16,64}\z/
  SAVE_AND_SEND_LOCK_WAIT_SECONDS = 20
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

  # The invoice this page saved under its key and its email state, as they
  # are now: what the page draws after a reload.
  def save_and_send_state
    invoice = save_and_send_lookup(save_and_send_key!)
    return render json: { saved: false, error: "Nothing has been saved from this page yet." }, status: :not_found unless invoice

    render json: save_and_send_payload(invoice).merge(saved: !invoice.archived?)
  rescue ArgumentError, ActionController::ParameterMissing => e
    render json: { error: e.message }, status: :unprocessable_entity
  end

  private

  def save_and_send_lookup(key)
    invoice_scope.payroll_visible.where(created_by_id: current_user&.id)
                 .where("invoices.source_metadata ->> 'save_and_send_key' = ?", key).order(:id).first
  end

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
    existing = save_and_send_lookup(key)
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
    return nil if InvoiceEmailState.unsendable_reason(invoice)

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
    render json: save_and_send_payload(invoice).merge(saved: false, step: "deleted", error: InvoiceEmailState.new(invoice).sentence),
           status: :gone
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
    return render_save_and_send_changed(current, outcome[:change]) if outcome[:change]
    return render_save_and_send_refused(current, outcome[:refused]) if outcome[:refused]

    payload = save_and_send_payload(current, outcome[:schedule])
    payload[:notice] = outcome[:notice] if outcome[:notice]
    render json: payload
  rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique, ArgumentError => e
    Rails.logger.warn("Invoice save and send: email step failed for invoice #{invoice.id}: #{e.class}: #{e.message}")
    reason = e.is_a?(ActiveRecord::RecordInvalid) ? e.record.errors.full_messages.to_sentence.presence : nil
    current = Invoice.find(invoice.id)
    render json: save_and_send_payload(current).merge(
      step: "email",
      error: "Invoice #{current.display_number} is saved and numbered, but its email couldn't be queued, so it wasn't sent." \
             "#{reason ? " #{reason}." : ''} Press Send to try once more."
    ), status: :unprocessable_entity
  end

  # Under the invoice's row lock (taken first, as on every path that emails an
  # invoice), InvoiceEmailState decides; the confirmation is checked again
  # between "is there one already?" and queueing a new one.
  def ensure_invoice_email!(invoice, recipients, confirmed)
    queued = nil
    outcome = Invoice.transaction do
      state = InvoiceEmailState.lock(invoice.id)
      existing = state.existing_for_page(recipients: recipients, seen_send_id: params[:seen_send_id].presence&.to_i)
      next existing if existing

      change = save_and_send_change(state.invoice, confirmed, recipients)
      next { change: change } if change

      queued = state.queue_from_page!(recipients: recipients, actor: current_user, finance_book: current_finance_book,
                                      acknowledged: ActiveModel::Type::Boolean.new.cast(params[:unknown_acknowledged]))
      { schedule: queued }
    rescue InvoiceEmailState::Refused => e
      { refused: e }
    end
    enqueue_invoice_email(queued) if queued
    outcome
  end

  def render_save_and_send_refused(invoice, refused)
    return render_save_and_send_deleted(invoice) if refused.kind == :deleted

    step, status = case refused.kind
    when :acknowledge then [ "confirm", :conflict ]
    when :stopped then [ "email", :conflict ]
    else [ "email", :unprocessable_entity ]
    end
    render json: save_and_send_payload(invoice).merge(step: step, error: refused.message), status: status
  end

  # The pending schedule is durable; the minute dispatcher picks it up if the
  # queue is down.
  def enqueue_invoice_email(schedule)
    InvoiceSendJob.perform_later(schedule.id)
  rescue StandardError => e
    Rails.logger.error("Save and send enqueue failed for schedule #{schedule.id}: #{e.class}: #{e.message}")
  end

  def save_and_send_payload(invoice, schedule = nil)
    state = InvoiceEmailState.new(invoice)
    schedule ||= state.latest
    {
      saved: true,
      invoice: InvoicePayloadBuilder.call(invoice, detailed: true),
      send_schedule: schedule && schedule.as_json(only: %i[id organization_id invoice_id recipients send_at status attempts
                                                           provider_reference last_error claimed_at first_claimed_at sent_at
                                                           created_at]).merge("delivery_unknown" => schedule.delivery_unknown?),
      email_state: state.to_h
    }
  end

  def same_recipients?(left, right)
    Array(left).map { |email| email.to_s.downcase }.sort == Array(right).map { |email| email.to_s.downcase }.sort
  end

  def save_and_send_money(value)
    ActiveSupport::NumberHelper.number_to_currency(value)
  end
end
