# frozen_string_literal: true

# Staff API payload for a document asked for on a Tax return (p2.56).
module TaxDocumentRequestPayload
  module_function

  def summary(request)
    document = request.tax_return_document
    {
      id: request.id, label: request.label, category: request.category, note: request.note,
      needed_by: request.needed_by&.iso8601, status: request.status, ask_round: request.ask_round,
      asked_at: request.asked_at.iso8601, asked_by: person(request.asked_by), ask_again_reason: request.ask_again_reason,
      received_at: request.received_at&.iso8601, received_via: request.received_via, received_by: person(request.received_by),
      document: (document && { id: document.id, filename: document.filename, scan_status: document.scan_status, deleted: document.deleted? }),
      file_problem: request.file_problem,
      cancelled_at: request.cancelled_at&.iso8601, cancelled_by: person(request.cancelled_by)
    }
  end

  def person(user)
    { id: user.id, name: user.name } if user
  end
end
