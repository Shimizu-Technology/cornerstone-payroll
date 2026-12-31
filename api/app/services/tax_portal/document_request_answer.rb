# frozen_string_literal: true

module TaxPortal
  # A client's upload that answers one document request (p2.56).
  #
  # find! looks the request up before anything is stored: it must belong to
  # the acting client's return. settle! runs inside the upload's transaction,
  # with the request's row locked, and only marks it received if it is still
  # needed in the round the client was looking at. The file is kept on the
  # return whatever happened to the request meanwhile, so nothing the client
  # sent is lost; the outcome says what to tell them:
  #
  # - received: this file answers it.
  # - already_received: another upload, or staff, got there first.
  # - asked_again: staff asked again while this was being sent, so it still
  #   shows as needed.
  # - not_needed: staff cancelled it meanwhile.
  class DocumentRequestAnswer
    class NotFound < StandardError; end

    OUTCOMES = %w[received already_received asked_again not_needed].freeze

    def self.find!(tax_return:, id:, ask_round:)
      raise NotFound unless id && ask_round

      request = TaxDocumentRequest.for_organization(tax_return.organization_id)
        .find_by(id: id, tax_return_id: tax_return.id, tax_client_id: tax_return.tax_client_id)
      raise NotFound unless request

      new(request, ask_round)
    end

    def initialize(request, ask_round)
      @id = request.id
      @organization_id = request.organization_id
      @ask_round = ask_round
    end

    # Returns [ outcome, request ].
    def settle!(document)
      request = TaxDocumentRequest.uncached { TaxDocumentRequest.for_organization(@organization_id).lock.find(@id) }
      return [ "not_needed", request ] if request.cancelled?
      return [ "asked_again", request ] if request.ask_round != @ask_round
      return [ "already_received", request ] if request.received?

      request.receive!(via: "portal", document: document)
      [ "received", request ]
    end
  end
end
