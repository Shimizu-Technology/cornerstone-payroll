# frozen_string_literal: true

# Reading the documents staff ask for from a request body, and recording them
# in the audit log (IDs and field names, never what was asked for). Include it
# in a TaxPractice::BaseController; @tax_return, when set, is the return.
module TaxDocumentRequestWrites
  extend ActiveSupport::Concern

  DOCUMENT_REQUEST_FIELDS = %i[label category note needed_by].freeze

  private

  # A list of items with parsed dates, or nil once a refusal is rendered.
  def requested_items
    list = params[:requests]
    unless list.is_a?(Array) && list.all? { |item| item.respond_to?(:permit) }
      render_tax_refused(code: "document_requests_required", resource_type: "TaxDocumentRequest", error: "Say what you need",
        metadata: { tax_return_id: @tax_return&.id }.compact)
      return nil
    end

    items = list.map do |item|
      fields = item.permit(*DOCUMENT_REQUEST_FIELDS)
      fields.to_h.symbolize_keys.merge(needed_by: parsed_date(fields[:needed_by]))
    end
    return items if items.none? { |item| item[:needed_by] == :invalid }

    refuse_needed_by
    nil
  end

  # A date, nil for none, or :invalid.
  def parsed_date(value)
    return nil if value.blank?
    return :invalid unless value.to_s.match?(TaxPracticeRecord::ISO_DATE)

    date = Date.iso8601(value.to_s)
    date.year.between?(2000, 2100) ? date : :invalid
  rescue Date::Error
    :invalid
  end

  def refuse_needed_by
    render_tax_refused(code: "needed_by_invalid", resource_type: "TaxDocumentRequest", error: "Choose a real date",
      metadata: { tax_return_id: @tax_return&.id, invalid_fields: %w[needed_by] }.compact)
  end

  def audit_document_request!(request, fields, notice: nil)
    record_tax_audit!("mutation", resource: request, tax_client_id: request.tax_client_id, metadata: {
      tax_return_id: request.tax_return_id, changed_fields: fields, status: request.status, ask_round: request.ask_round,
      received_via: request.received_via, tax_return_document_id: request.tax_return_document_id,
      tax_practice_notification_id: notice&.id, client_email: notice&.status
    }.compact)
  end
end
