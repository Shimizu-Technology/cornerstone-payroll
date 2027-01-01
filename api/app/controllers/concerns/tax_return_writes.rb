# frozen_string_literal: true

# What every write to a Tax return shares, whichever endpoint makes it: the
# fields staff may send and their checks, the stage lock, the history and
# audit entries, the client's status email after a move, and the refusals of
# the signature and review rules. Include it in a TaxPractice::BaseController.
module TaxReturnWrites
  extend ActiveSupport::Concern

  EDITABLE = %i[
    tax_year return_type form_type jurisdiction priority due_on assigned_to_id reviewed_by_id filing_status filed_at
    drt_confirmation irs_confirmation signature_status signed_at tax_outcome_status tax_outcome_amount_cents tax_outcome_notes
    base_fee_cents discount_amount_cents discount_reason amount_paid_cents payment_status payment_notes
    portal_visible documents_enabled bill_shared bill_due_on notes received_at notice_category notice_number notice_received_on
    payroll_notice_reference related_tax_return_id
  ].freeze
  FEE_LINE_FIELDS = %i[label amount_cents notes].freeze
  ID_FIELDS = %w[tax_client_id tax_workflow_stage_id assigned_to_id reviewed_by_id related_tax_return_id].freeze
  SIGNATURE_REFUSAL = "signature_required_before_filing"

  private

  # The client status email for the move (TaxReturns::StageNotice), or
  # nil. skip_client_email: true records it as skipped by staff.
  # With real_skip_reason: true as well (every page that moves one return
  # skips the email unless somebody saw it and left it on), a reason the email
  # couldn't have gone anyway is recorded before staff's choice. It runs in
  # one savepoint, so a failure is reported and never undoes the move.
  def client_email_after_move(previous_stage_id)
    notice = TaxReturn.transaction(requires_new: true) do
      TaxReturns::StageNotice.enqueue_for(@tax_return, from: previous_stage_id, to: @tax_return.stage,
        actor: current_user, skip: true_param?(:skip_client_email), real_skip_reason: true_param?(:real_skip_reason))
    end
    notice && TaxReturns::StageNotice.payload(notice)
  rescue StandardError => error
    Rails.error.report(error, handled: true, context: { tax_return_id: @tax_return.id, area: "tax_stage_notice" })
    nil
  end

  # What was recorded when the return entered the stage it is in, for a
  # request that moved nothing because it's there already: the answer to the
  # first try was lost, or somebody else moved it. nil when there is none.
  def client_email_already_recorded
    notice = TaxReturns::StageNotice.recorded_for(@tax_return)
    notice && TaxReturns::StageNotice.payload(notice)
  end

  def true_param?(key)
    ActiveModel::Type::Boolean.new.cast(params[key]) == true
  end

  # Staff may say which day the taxpayer signed or the return was filed
  # (both are often recorded later). Neither falls after today in Guam.
  def refuse_future_dates!(tax_return)
    today_ends = Time.current.in_time_zone("Pacific/Guam").end_of_day
    future = %i[signed_at filed_at].select { |field| tax_return.attribute_changed?(field) && tax_return[field]&.after?(today_ends) }
    return if future.empty?

    future.each { |field| tax_return.errors.add(field, "can't be in the future") }
    raise ActiveRecord::RecordInvalid, tax_return
  end

  def refuse_archived_client
    render_tax_refused(code: "tax_client_archived", resource_type: "TaxReturn",
      error: "Returns can't be added to an archived client")
  end

  def return_params
    permitted = params.require(:tax_return).permit(*EDITABLE, fee_line_items: FEE_LINE_FIELDS)
    permitted[:fee_line_items] = [] if params[:tax_return].key?(:fee_line_items) && params[:tax_return][:fee_line_items].blank?
    permitted
  end

  # The return's stage, locked FOR SHARE so an admin can't change its
  # flags while the return is checked against them (the database
  # trigger takes the same lock). A stage outside the organization isn't
  # found and is left for validation to refuse.
  def lock_stage_for_share!(tax_return)
    return if tax_return.tax_workflow_stage_id.blank?

    locked = TaxWorkflowStage.for_organization(tax_organization).lock("FOR SHARE").find_by(id: tax_return.tax_workflow_stage_id)
    tax_return.stage = locked if locked
  end

  # fee_line_items, when sent, must be blank (clears them) or a list of
  # objects; anything else is refused rather than ignored or emptied.
  def valid_fee_line_items_shape?
    body = params[:tax_return]
    return true unless body.respond_to?(:key?) && body.key?(:fee_line_items)

    raw = body[:fee_line_items]
    return true if raw.nil? || raw == "" || raw == []
    return true if raw.is_a?(Array) && raw.all? { |item| item.is_a?(ActionController::Parameters) || item.is_a?(Hash) }

    render_tax_refused(code: "fee_line_items_invalid", resource_type: "TaxReturn",
      error: "fee_line_items must be a list of objects with label and amount_cents",
      metadata: { invalid_fields: %w[fee_line_items], tax_return_id: @tax_return&.id }.compact)
    false
  end

  # IDs in the body must be positive bigints; a missing record is a
  # validation error (or a logged 404 for the client).
  def valid_reference_ids?
    body = params[:tax_return]
    return true unless body.respond_to?(:key?)

    invalid = ID_FIELDS.select { |field| body.key?(field) && body[field].present? && tax_record_id(body[field]).nil? }
    return true if invalid.empty?

    render_tax_refused(code: "invalid_reference_id", resource_type: "TaxReturn", error: "Invalid record ID",
      metadata: { invalid_fields: invalid })
    false
  end

  # Runs the block in a transaction, then records the return's workflow
  # events and the mutation, then after_record (still in the transaction).
  # A refusal is logged and rendered as 422.
  def save_return!(tax_return, stage_change: false, after_record: nil)
    created = tax_return.new_record?
    TaxReturn.transaction(requires_new: true) do
      yield
      next unless tax_return.saved_changes?

      record_return_write!(tax_return, created: created, stage_change: stage_change)
      after_record&.call
    end
  rescue TaxReturns::Review::Refusal, ActiveRecord::RecordInvalid, ActiveRecord::StatementInvalid => error
    render_return_refused(tax_return, error)
  end

  # The history and audit entry for a return's last save, in the caller's
  # transaction. event_metadata: IDs kept with the creation or move.
  def record_return_write!(tax_return, created: false, stage_change: false, event_metadata: {}, audit_metadata: {})
    TaxReturnWorkflowEvent.record_return_changes!(tax_return, actor: current_user, metadata: event_metadata)
    record_tax_audit!("mutation", resource: tax_return, tax_client_id: tax_return.tax_client_id, metadata: {
      changed_fields: (tax_return.saved_changes.keys - %w[id updated_at created_at]).sort, created: created,
      stage_id: (tax_return.tax_workflow_stage_id if stage_change || created)
    }.compact.merge(audit_metadata))
  end

  # The logged 422 for a write the return's rules refused, once its
  # transaction has rolled back. Raises anything that isn't such a refusal.
  def render_return_refused(tax_return, error)
    case error
    when TaxReturns::Review::Refusal
      render_tax_refused(code: error.code, record: tax_return, error: error.message)
    when ActiveRecord::RecordInvalid
      if tax_return.signature_refused?
        render_signature_refused(tax_return)
      elsif (code = tax_return.review_refusal)
        render_review_refused(tax_return, code)
      elsif tax_return.errors.of_kind?(:tax_year, :taken)
        render_tax_refused(code: "tax_return_duplicate", record: tax_return)
      else
        render_tax_refused(code: "tax_return_invalid", record: tax_return)
      end
    when ActiveRecord::RecordNotUnique
      tax_return.errors.add(:tax_year, "already has a return of this type and form for the client")
      render_tax_refused(code: "tax_return_duplicate", record: tax_return)
    else
      render_return_guard_refused(tax_return, error)
    end
  end

  # The same rules, refused by the database.
  def render_return_guard_refused(tax_return, error)
    message = error.message.to_s
    if message.include?(TaxReturnReviewGuards::EDIT_ERROR)
      return render_review_refused(tax_return, TaxReturn::REVIEW_EDIT_BLOCKED)
    end
    if message.include?(TaxReturnReviewGuards::REVIEW_ERROR) || message.include?(TaxReturnReviewGuards::FILING_CHECK)
      return render_review_refused(tax_return, TaxReturn::REVIEW_REQUIRED)
    end
    if message.include?(TaxReturnReviewGuards::APPROVAL_ERROR)
      return render_tax_refused(code: "tax_review_stale", record: tax_return,
        error: "This approval couldn’t be saved. Reload the return and review it again.")
    end
    raise error unless signature_violation?(error)

    tax_return.errors.add(:signature_status, TaxReturn::SIGNATURE_REQUIRED, message: "must be signed or waived first")
    render_signature_refused(tax_return)
  end

  def render_review_refused(tax_return, code)
    render_tax_refused(code: code.to_s, record: tax_return, error: TaxReturn::REVIEW_MESSAGES.fetch(code),
      metadata: { stage_id: tax_return.tax_workflow_stage_id })
  end

  def render_signature_refused(tax_return)
    render_tax_refused(code: SIGNATURE_REFUSAL, record: tax_return,
      error: "The return needs a signed or waived signature before it can be filed or enter this stage",
      metadata: { stage_id: tax_return.tax_workflow_stage_id })
  end

  def signature_violation?(error)
    message = error.message.to_s
    message.include?(TaxReturnWorkflowGuards::SIGNATURE_ERROR) || message.include?("tax_returns_signature_before_filing")
  end
end
