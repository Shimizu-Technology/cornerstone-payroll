# frozen_string_literal: true

module TaxPortal
  # Tax Client Portal payload for published Tax returns (#984). Shows only
  # what a taxpayer needs: the return's identity and status, a progress
  # stepper over the organization's active stages, action items from the
  # current stage's portal_action_kind (never its slug or name), the documents
  # staff asked for by name, and counts of the client's visible documents.
  # Staff notes, fees, assignees and other internal fields never appear.
  #
  # Named requests decide what to say about documents: while one is needed the
  # client is told how many, and once all are in, that nothing else is needed.
  # Without any, a "documents needed" stage says so until an upload comes in.
  # When there is nothing left to send, a "documents needed" stage is shown as
  # "Documents received" here, so its name and description (often written for
  # staff) never contradict that.
  #
  # Call it inside the portal scope: stages, documents and requests are read
  # through the tax_portal_select policies.
  class ReturnPresenter
    ACTION_ITEMS = {
      "documents_needed" => "Upload the documents your tax preparer asked for.",
      "ready_to_sign" => "Your return is ready for your signature. Contact your tax preparer to sign.",
      "ready_for_pickup" => "Your completed return is ready for pickup."
    }.freeze
    BLOCKED_STATUSES = %w[infected error].freeze
    ALL_RECEIVED = "You’ve sent everything we asked for."
    NOTHING_ELSE = "Nothing else is needed from you right now."
    DOCUMENTS_IN_STAGE = { name: "Documents received", description: "We’re looking over what you sent." }.freeze

    def initialize(organization_id:, returns:, can_upload:)
      @organization_id = organization_id
      @returns = returns
      @can_upload = can_upload
    end

    def summaries
      @returns.map { |tax_return| summary(tax_return) }
    end

    def summary(tax_return)
      current = stages.find { |stage| stage.id == tax_return.tax_workflow_stage_id }
      counts = document_counts.fetch(tax_return.id, empty_counts)
      requests = document_requests.fetch(tax_return.id, [])
      documents_in = documents_in?(current, requests, counts[:portal_upload_received])
      {
        id: tax_return.id, tax_year: tax_return.tax_year, return_type: tax_return.return_type,
        form_type: tax_return.form_type, jurisdiction: tax_return.jurisdiction,
        filing_status: tax_return.filing_status, signature_status: tax_return.signature_status,
        documents_enabled: tax_return.documents_enabled,
        received_at: tax_return.received_at&.iso8601, completed_at: tax_return.completed_at&.iso8601,
        current_stage: (stage_payload(current, documents_in) if current),
        progress: progress(current, documents_in),
        action_items: action_items(tax_return, current, requests, counts[:portal_upload_received]),
        document_requests: requests.map { |request| DocumentRequestPayload.summary(request) },
        documents_waiting_count: requests.count(&:needed?),
        documents: counts.except(:portal_upload_received)
      }
    end

    private

    def stages
      @stages ||= TaxWorkflowStage.for_organization(@organization_id).active.ordered.to_a
    end

    def stage_payload(stage, documents_in)
      { id: stage.id, name: stage.name, description: stage.description, color: stage.color,
        portal_action_kind: stage.portal_action_kind, is_terminal: stage.is_terminal }
        .merge(documents_in ? DOCUMENTS_IN_STAGE : {})
    end

    # Whether the stage still says "documents needed" when there is nothing
    # left to send: every named request is in, or none was named and an
    # upload came in.
    def documents_in?(stage, requests, portal_upload_received)
      return false unless stage&.portal_action_kind == "documents_needed"

      requests.any? ? requests.none?(&:needed?) : portal_upload_received
    end

    # Each active stage in order: complete before the current one, current,
    # then upcoming. A return without a visible stage shows every step upcoming.
    def progress(current, documents_in)
      index = current && stages.index(current)
      stages.each_with_index.map do |stage, position|
        state = if index.nil? || position > index then "upcoming"
        elsif position == index then "current"
        else "complete"
        end
        name = state == "current" && documents_in ? DOCUMENTS_IN_STAGE.fetch(:name) : stage.name
        { id: stage.id, name: name, color: stage.color, state: state }
      end
    end

    # What the client should do next, first thing first.
    def action_items(tax_return, current, requests, portal_upload_received)
      kind = current&.portal_action_kind
      upload_allowed = tax_return.documents_enabled && @can_upload
      stage_items = ACTION_ITEMS.key?(kind) && kind != "documents_needed" ? [ { kind: kind, message: ACTION_ITEMS.fetch(kind) } ] : []
      if requests.any?
        waiting = requests.count(&:needed?)
        return [ waiting_item(waiting, upload_allowed), *stage_items ] if waiting.positive?

        # "Nothing else is needed" only when that is true of the whole return.
        done = stage_items.empty? ? "#{ALL_RECEIVED} #{NOTHING_ELSE}" : ALL_RECEIVED
        return [ *stage_items, { kind: "all_documents_received", message: done } ]
      end
      return stage_items unless kind == "documents_needed"

      if portal_upload_received
        # A saved upload records receipt, but nothing was asked for by name to mark complete.
        return [ { kind: "documents_received", upload_allowed: upload_allowed,
          message: "We received an upload for this return. Your tax preparer can tell you if anything else is needed." } ]
      end

      [ { kind: kind, message: ACTION_ITEMS.fetch(kind), upload_allowed: upload_allowed } ]
    end

    def waiting_item(count, upload_allowed)
      things = count == 1 ? "1 thing is" : "#{count} things are"
      { kind: "document_requests", count: count, upload_allowed: upload_allowed,
        message: @can_upload ? "#{things} waiting for you to send." : "#{things} still needed from the taxpayer." }
    end

    # { tax_return_id => what was asked for on it }, still needed first.
    def document_requests
      @document_requests ||= TaxDocumentRequest.not_cancelled
        .where(organization_id: @organization_id, tax_return_id: @returns.map(&:id)).ordered.to_a
        .sort_by { |request| [ request.needed? ? 0 : 1, request.id ] }.group_by(&:tax_return_id)
    end

    def document_counts
      @document_counts ||= TaxReturnDocument.portal_listed
        .where(organization_id: @organization_id, tax_return_id: @returns.map(&:id))
        .group(:tax_return_id, :scan_status, :upload_source).count
        .each_with_object({}) do |((return_id, status, source), count), counts|
          bucket = counts[return_id] ||= empty_counts
          bucket[:portal_upload_received] = true if source == "portal" && !BLOCKED_STATUSES.include?(status)
          key = if status == TaxReturnDocument::DOWNLOADABLE_STATUS then :available_count
          elsif BLOCKED_STATUSES.include?(status) then :blocked_count
          else :processing_count
          end
          bucket[key] += count
        end
    end

    def empty_counts
      { available_count: 0, processing_count: 0, blocked_count: 0, portal_upload_received: false }
    end
  end
end
