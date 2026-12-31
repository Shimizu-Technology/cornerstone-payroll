# frozen_string_literal: true

module TaxReturns
  # Whether what a "documents needed" stage waits for has come in: the one
  # rule the client portal and the stage's email share, so they never tell a
  # client different things (p2.56).
  #
  # - :waiting: something asked for by name is still needed.
  # - :all_received: everything asked for by name is in.
  # - :upload_received: nothing named is waiting, and the client sent a file.
  # - :none_left: staff took what they had asked for off the list.
  # - :nothing: none of these, so the stage itself is asking.
  #
  # Only what happened since the return last changed stage counts: a return
  # staff move back to "documents needed" is waiting again, whatever it had
  # before. tax_returns.stage_changed_at is empty until the first move.
  module DocumentsIn
    BLOCKED_STATUSES = %w[infected error].freeze

    module_function

    # requests: every request on the return, cancelled ones too.
    # last_upload_at: when the client last sent a file no virus check has
    # refused.
    def state(tax_return, requests:, last_upload_at:)
      return :waiting if requests.any?(&:needed?)
      return :all_received if since_move?(tax_return, requests.filter_map(&:received_at).max)
      return :upload_received if since_move?(tax_return, last_upload_at)
      return :none_left if since_move?(tax_return, requests.filter_map(&:cancelled_at).max)

      :nothing
    end

    # Read fresh, for the email about to go.
    def current_state(tax_return)
      TaxDocumentRequest.uncached do
        state(tax_return,
          requests: TaxDocumentRequest.for_organization(tax_return.organization_id).where(tax_return_id: tax_return.id).to_a,
          last_upload_at: TaxReturnDocument.portal_listed.for_organization(tax_return.organization_id)
            .where(tax_return_id: tax_return.id, upload_source: "portal").where.not(scan_status: BLOCKED_STATUSES).maximum(:created_at))
      end
    end

    def since_move?(tax_return, time)
      time.present? && (tax_return.stage_changed_at.nil? || time > tax_return.stage_changed_at)
    end
  end
end
