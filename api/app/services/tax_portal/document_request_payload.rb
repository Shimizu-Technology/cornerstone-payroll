# frozen_string_literal: true

module TaxPortal
  # What the client sees about a document their tax preparer asked for
  # (p2.56): never who at the firm asked.
  module DocumentRequestPayload
    module_function

    def summary(request)
      {
        id: request.id, label: request.label, category: request.category, note: request.note,
        needed_by: request.needed_by&.iso8601, status: request.status, ask_round: request.ask_round,
        asked_at: request.asked_at.iso8601, ask_again_reason: request.ask_again_reason, file_problem: request.file_problem,
        received_at: request.received_at&.iso8601, on_paper: request.received_via == "paper"
      }
    end
  end
end
