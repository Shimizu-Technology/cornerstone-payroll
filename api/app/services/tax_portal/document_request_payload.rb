# frozen_string_literal: true

module TaxPortal
  # What the client sees about a document their tax preparer asked for
  # (p2.56): never who at the firm asked. document_id is there only for a file
  # the client sent from here, which their own list already shows.
  module DocumentRequestPayload
    module_function

    def summary(request)
      {
        id: request.id, label: request.label, category: request.category, note: request.note,
        needed_by: request.needed_by&.iso8601, status: request.status, ask_round: request.ask_round,
        ask_again_reason: request.ask_again_reason, file_problem: request.file_problem,
        received_at: request.received_at&.iso8601, on_paper: request.received_via == "paper",
        document_id: (request.tax_return_document_id if request.received_via == "portal")
      }
    end
  end
end
