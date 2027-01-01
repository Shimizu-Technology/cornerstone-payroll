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
      jurisdiction: tax_return.jurisdiction, source: tax_return.source, priority: tax_return.priority,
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
      client: client_contact(tax_return.tax_client), document_count: document_count,
