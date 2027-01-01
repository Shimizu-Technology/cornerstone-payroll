# frozen_string_literal: true

# Staff API payloads for Tax workflow stages, Tax returns and Notice
# Responses (#972). Amounts are whole cents. The balance due and
# payment status are the bill's (TaxReturns::Bill): what the client owes,
# linked invoice included. Lists read them with TaxReturns::BillSql.with_bill.
module TaxReturnPayload
  STAGE_FIELDS = %i[
    id name slug description color position notify_client is_active requires_signature_before_entry
    requests_signature_on_entry is_terminal portal_action_kind platform_default_key requires_review_before_entry
  ].freeze

  EDIT_FIELDS = %w[
    tax_year return_type form_type jurisdiction priority due_on assigned_to_id reviewed_by_id
    notice_category notice_number notice_received_on payroll_notice_reference notes
  ].freeze

  module_function

  def stage(stage)
    stage.slice(*STAGE_FIELDS).symbolize_keys
  end

  # Every stage of one firm, each saying whether being in it means "waiting
  # for review". The web sends returns there and never works it out again.
  def stages(stages)
    review_stage = TaxReturns::NextStep.review_queue_stage(stages)
    stages.map { |item| stage(item).merge(is_review_stage: item == review_stage) }
  end

  # next_step is TaxReturns::NextStep's answer for the person reading.
  def summary(tax_return, bill: nil, next_step: nil)
    bill ||= TaxReturns::Bill.for(tax_return) unless tax_return.has_attribute?(:bill_balance_cents)
    {
      id: tax_return.id, tax_client_id: tax_return.tax_client_id, client_display_name: tax_return.tax_client.display_name,
      tax_year: tax_return.tax_year, return_type: tax_return.return_type, form_type: tax_return.display_form_type,
      jurisdiction: tax_return.jurisdiction, agency_name: tax_return.display_agency, source: tax_return.source, priority: tax_return.priority,
      due_on: tax_return.due_on&.iso8601, late: tax_return.late?, stage: stage_reference(tax_return.stage),
      assigned_to: user_reference(tax_return.assigned_to, tax_return.legacy_assigned_actor_name),
      reviewed_by: user_reference(tax_return.reviewed_by, tax_return.legacy_reviewed_actor_name),
      filing_status: tax_return.filing_status, filed_at: tax_return.filed_at&.iso8601,
      signature_status: tax_return.signature_status, tax_outcome_status: tax_return.tax_outcome_status,
      tax_outcome_amount_cents: tax_return.tax_outcome_amount_cents,
      payment_status: bill ? bill.payment_status(tax_return) : tax_return.bill_payment_status,
      final_fee_cents: tax_return.final_fee_cents,
      balance_due_cents: bill ? bill.balance_cents : tax_return.bill_balance_cents,
      portal_visible: tax_return.portal_visible, documents_enabled: tax_return.documents_enabled,
      notice_category: tax_return.notice_category, received_at: tax_return.received_at&.iso8601,
      completed_at: tax_return.completed_at&.iso8601, created_at: tax_return.created_at.iso8601,
      updated_at: tax_return.updated_at.iso8601
    }.merge(notice_routing(tax_return)).merge(next_step ? { next_step: next_step } : {})
  end

  # steps answers for a list of returns (TaxReturns::NextStep).
  def detail(tax_return, income_sources:, events:, document_count: nil, steps: nil)
    bill = TaxReturns::Bill.for(tax_return)
    next_step = steps&.for([ tax_return ], bills: { tax_return.id => bill })&.fetch(tax_return.id)
    payload = summary(tax_return, bill: bill, next_step: next_step).merge(
      edit_fields: edit_fields(tax_return), client: client_contact(tax_return.tax_client), document_count: document_count,
      drt_confirmation: tax_return.drt_confirmation, irs_confirmation: tax_return.irs_confirmation,
      signature_requested_at: tax_return.signature_requested_at&.iso8601, signed_at: tax_return.signed_at&.iso8601,
      tax_outcome_notes: tax_return.tax_outcome_notes, base_fee_cents: tax_return.base_fee_cents,
      fee_line_items: tax_return.fee_line_items, fee_line_items_total_cents: tax_return.fee_line_items_total_cents,
      gross_fee_cents: tax_return.gross_fee_cents, discount_amount_cents: tax_return.discount_amount_cents,
      discount_reason: tax_return.discount_reason, amount_paid_cents: tax_return.amount_paid_cents,
      credit_cents: tax_return.credit_cents, paid_at: tax_return.paid_at&.iso8601, payment_notes: tax_return.payment_notes,
      linked_invoice_id: tax_return.linked_invoice_id, bill: bill.payload, bill_shared: tax_return.bill_shared,
      bill_due_on: tax_return.bill_due_on&.iso8601,
      notes: tax_return.notes, notice_number: tax_return.notice_number,
      notice_received_on: tax_return.notice_received_on&.iso8601,
      payroll_notice_reference: tax_return.payroll_notice_reference, related_tax_return_id: tax_return.related_tax_return_id,
      income_sources: income_sources.map { |source| income_source(source) }, events: events.map { |item| event(item) }
    )
    if tax_return.notice?
      payload[:notice_routing] = payload.fetch(:notice_routing).merge(
        letter: TaxReturns::LetterDetails.read(tax_return).merge(
          "received_on" => payload[:notice_received_on], "number" => payload[:notice_number], "answer_by" => payload[:due_on]
        )
      )
    end
    payload
  end

  def edit_fields(tax_return)
    tax_return.attributes.slice(*EDIT_FIELDS, *TaxReturns::LetterDetails::FIELDS.keys).tap do |fields|
      fields["form_type"] = fields["form_type"]&.sub(/ · [0-9a-f]{32}\z/, "") if tax_return.notice?
    end.as_json
  end

  # How to reach the client, so the return's page needs no second read of the
  # client's record. Only what a phone call or a letter takes: nothing else.
  def client_contact(client)
    {
      short_name: (client.individual? && client.first_name.presence) || client.display_name,
      phone: client.phone, email: client.email, mailing_address: client.mailing_address
    }
  end

  def income_source(source)
    source.slice(:id, :source_type, :payer_name, :notes).symbolize_keys
      .merge(created_at: source.created_at.iso8601, updated_at: source.updated_at.iso8601)
  end

  def event(event)
    {
      id: event.id, event_type: event.event_type, description: event.description, old_value: event.old_value,
      new_value: event.event_type == "return_created" ? event.new_value&.sub(/ · [0-9a-f]{32}\z/, "") : event.new_value, metadata: event.metadata.except("request_key", "request_digest"), actor_type: event.actor_type,
      actor_user_id: event.actor_user_id, actor_name: event.actor_name || event.legacy_actor_name,
      occurred_at: event.occurred_at.iso8601
    }
  end

  # The routing cue for Notice Responses; nothing for other returns.
  def notice_routing(tax_return)
    tax_return.notice? ? { notice_routing: TaxReturn::NOTICE_ROUTING, notice_number: tax_return.notice_number } : {}
  end

  def stage_reference(stage)
    stage&.slice(:id, :name, :slug, :color, :is_terminal, :portal_action_kind)&.symbolize_keys
  end

  def user_reference(user, legacy_name)
    return { id: user.id, name: user.name } if user
    return { id: nil, name: legacy_name } if legacy_name

    nil
  end
end
