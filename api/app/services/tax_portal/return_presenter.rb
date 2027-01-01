# frozen_string_literal: true

module TaxPortal
  # Tax Client Portal payload for published Tax returns (#984). Shows only
  # what a taxpayer needs: the return's identity and status, a progress
  # stepper over the organization's active stages, action items from the
  # current stage's portal_action_kind (never its slug or name), the documents
  # staff asked for by name, the bill the client can see, and counts of the
  # client's visible documents. Staff notes, fees, assignees and other internal
  # fields never appear; the bill staff chose to show is
  # TaxPortal::BillPresenter's.
  #
  # A balance on that bill is something left to do too, so the client is never
  # told that nothing else is needed beside it. Someone who can't see the bill
  # (BillPresenter gives them nil) isn't told about it here either.
  #
  # Named requests decide what to say about documents: while one is needed the
  # client is told how many, and once all are in, that nothing else is needed.
  # Without any, a "documents needed" stage says so until an upload comes in.
  # A return staff move back to that stage is waiting again until something
  # comes in after the move (TaxReturns::DocumentsIn, which the stage's email
  # follows too). When there is nothing left to send, the stage is shown as
  # "Documents received" here (or, once staff took everything off the list,
  # "With your tax preparer"), so its name and description (often written for
  # staff) never contradict that. The seeded description, written for staff,
  # is put in the client's words; a firm's own is shown as it is.
  #
  # Call it inside the portal scope: stages, documents and requests are read
  # through the tax_portal_select policies.
  class ReturnPresenter
    ACTION_ITEMS = {
      "documents_needed" => "Upload the documents your tax preparer asked for.",
      "ready_to_sign" => "Your return is ready for your signature. Contact your tax preparer to sign.",
      "ready_for_pickup" => "Your completed return is ready for pickup."
    }.freeze
    # A signature still asked for once the return has moved past the stage that asks.
    SIGNATURE_NEEDED = { kind: "signature_needed", message: "We still need your signature. Contact your tax preparer to sign." }.freeze
    MORE_NEEDED = "We need something more from you. Contact your tax preparer if you’re not sure what."
    BLOCKED_STATUSES = TaxReturns::DocumentsIn::BLOCKED_STATUSES
    SEEDED_DESCRIPTION = TaxWorkflowStage::PLATFORM_DEFAULTS
      .find { |stage| stage[:platform_default_key] == "documents_pending" }.fetch(:description)
    CLIENT_DESCRIPTION = "We’re waiting for your documents."
    ALL_RECEIVED = "You’ve sent everything we asked for."
    NOTHING_ELSE = "Nothing else is needed from you right now."
    NOTHING_NEEDED = { kind: "nothing_needed", message: "Nothing is needed from you right now." }.freeze
    DOCUMENTS_IN_STAGE = { name: "Documents received", description: "We’re looking over what you sent." }.freeze
    # What a "documents needed" stage is called once it isn't waiting for any.
    SETTLED_STAGE = {
      all_received: DOCUMENTS_IN_STAGE, upload_received: DOCUMENTS_IN_STAGE,
      none_left: { name: "With your tax preparer", description: "If we need anything from you, it will be listed here." }.freeze
    }.freeze

    # bills: a TaxPortal::BillPresenter for the same returns and link.
    def initialize(organization_id:, returns:, can_upload:, bills:)
      @organization_id = organization_id
      @returns = returns
      @can_upload = can_upload
      @bills = bills
    end

    def summaries
      @returns.map { |tax_return| summary(tax_return) }
    end

    def summary(tax_return)
      current = stages.find { |stage| stage.id == tax_return.tax_workflow_stage_id }
      counts = document_counts.fetch(tax_return.id, empty_counts)
      asked = document_requests.fetch(tax_return.id, [])
      requests = asked.reject(&:cancelled?)
      # What a "documents needed" stage is waiting for; nil on any other stage.
      state = if current&.portal_action_kind == "documents_needed"
        TaxReturns::DocumentsIn.state(tax_return, requests: asked, last_upload_at: counts[:last_upload_at])
      end
      settled = SETTLED_STAGE[state]
      bill = @bills.bill(tax_return)
      {
        id: tax_return.id, tax_year: tax_return.tax_year, return_type: tax_return.return_type,
        form_type: tax_return.display_form_type, jurisdiction: tax_return.jurisdiction, agency_name: tax_return.display_agency,
        letter_printed_on: tax_return.letter_printed_on&.iso8601,
        filing_status: tax_return.filing_status, signature_status: tax_return.signature_status,
        documents_enabled: tax_return.documents_enabled,
        received_at: tax_return.received_at&.iso8601, completed_at: tax_return.completed_at&.iso8601,
        current_stage: (stage_payload(current, settled) if current),
        progress: progress(current, settled),
        action_items: action_items(tax_return, current, requests, state, bill),
        document_requests: requests.map { |request| DocumentRequestPayload.summary(request) },
        documents_waiting_count: requests.count(&:needed?),
        documents: counts.except(:last_upload_at),
        bill: bill
      }
    end

    private

    def stages
      @stages ||= TaxWorkflowStage.for_organization(@organization_id).active.ordered.to_a
    end

    def stage_payload(stage, settled)
      { id: stage.id, name: stage.name, description: description(stage), color: stage.color,
        portal_action_kind: stage.portal_action_kind, is_terminal: stage.is_terminal }
        .merge(settled || {})
    end

    def description(stage)
      seeded = stage.portal_action_kind == "documents_needed" && stage.description == SEEDED_DESCRIPTION
      seeded ? CLIENT_DESCRIPTION : stage.description
    end

    # Each active stage in order: complete before the current one, current,
    # then upcoming. A return without a visible stage shows every step upcoming.
    def progress(current, settled)
      index = current && stages.index(current)
      stages.each_with_index.map do |stage, position|
        state = if index.nil? || position > index then "upcoming"
        elsif position == index then "current"
        else "complete"
        end
        name = state == "current" && settled ? settled.fetch(:name) : stage.name
        { id: stage.id, name: name, color: stage.color, state: state }
      end
    end

    # What the client should do next, first thing first.
    def action_items(tax_return, current, requests, state, bill)
      kind = current&.portal_action_kind
      upload_allowed = tax_return.documents_enabled && @can_upload
      other = other_items(tax_return, kind, bill)
      waiting = requests.count(&:needed?)
      return [ waiting_item(waiting, upload_allowed), *other ] if waiting.positive?

      case state
      when :nothing
        [ { kind: kind, message: requests.any? ? MORE_NEEDED : ACTION_ITEMS.fetch(kind), upload_allowed: upload_allowed }, *other ]
      when :upload_received
        # A saved upload records receipt, but nothing was asked for by name to mark complete.
        [ *other, { kind: "documents_received", upload_allowed: upload_allowed,
          message: "We received an upload for this return. Your tax preparer can tell you if anything else is needed." } ]
      when :none_left
        other.empty? ? [ NOTHING_NEEDED ] : other
      else
        return other if requests.empty?

        # "Nothing else is needed" only when that is true of the whole return.
        [ *other, { kind: "all_documents_received", message: other.empty? ? "#{ALL_RECEIVED} #{NOTHING_ELSE}" : ALL_RECEIVED } ]
      end
    end

    # What the client has to do besides sending documents.
    def other_items(tax_return, kind, bill)
      items = []
      items << { kind: kind, message: ACTION_ITEMS.fetch(kind) } if ACTION_ITEMS.key?(kind) && kind != "documents_needed"
      items << SIGNATURE_NEEDED if tax_return.signature_status == "requested" && kind != "ready_to_sign"
      items << bill_item(bill) if bill && bill.fetch(:balance_cents, 0).positive?
      items
    end

    # Says who is owed, so the firm's fee isn't read as tax owed to the government.
    def bill_item(bill)
      owed = ActiveSupport::NumberHelper.number_to_currency(bill.fetch(:balance_cents) / 100r, precision: 2)
      { kind: "bill_due", message: "You still owe your tax preparer #{owed} for this return." }
    end

    def waiting_item(count, upload_allowed)
      things = count == 1 ? "1 thing is" : "#{count} things are"
      { kind: "document_requests", count: count, upload_allowed: upload_allowed,
        message: @can_upload ? "#{things} waiting for you to send." : "#{things} still needed from the taxpayer." }
    end

    # { tax_return_id => what was asked for on it, cancelled or not }, still needed first.
    def document_requests
      @document_requests ||= TaxDocumentRequest
        .where(organization_id: @organization_id, tax_return_id: @returns.map(&:id)).ordered.to_a
        .sort_by { |request| [ request.needed? ? 0 : 1, request.id ] }.group_by(&:tax_return_id)
    end

    def document_counts
      @document_counts ||= TaxReturnDocument.portal_listed
        .where(organization_id: @organization_id, tax_return_id: @returns.map(&:id))
        .group(:tax_return_id, :scan_status, :upload_source)
        .pluck(:tax_return_id, :scan_status, :upload_source, Arel.sql("COUNT(*)"), Arel.sql("MAX(tax_return_documents.created_at)"))
        .each_with_object({}) do |(return_id, status, source, count, last_at), counts|
          bucket = counts[return_id] ||= empty_counts
          if source == "portal" && !BLOCKED_STATUSES.include?(status)
            bucket[:last_upload_at] = [ bucket[:last_upload_at], last_at ].compact.max
          end
          key = if status == TaxReturnDocument::DOWNLOADABLE_STATUS then :available_count
          elsif BLOCKED_STATUSES.include?(status) then :blocked_count
          else :processing_count
          end
          bucket[key] += count
        end
    end

    def empty_counts
      { available_count: 0, processing_count: 0, blocked_count: 0, last_upload_at: nil }
    end
  end
end
