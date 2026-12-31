# frozen_string_literal: true

module TaxPortal
  # Tax Client Portal payload for published Tax returns (#984). Shows only
  # what a taxpayer needs: the return's identity and status, a progress
  # stepper over the organization's active stages, action items from the
  # current stage's portal_action_kind (never its slug or name) and counts of
  # the client's visible documents. Staff notes, fees, assignees and other
  # internal fields never appear; the bill staff chose to show is
  # TaxPortal::BillPresenter's.
  #
  # Call it inside the portal scope: stages and documents are read through the
  # tax_portal_select policies.
  class ReturnPresenter
    ACTION_ITEMS = {
      "documents_needed" => "Upload the documents your tax preparer asked for.",
      "ready_to_sign" => "Your return is ready for your signature. Contact your tax preparer to sign.",
      "ready_for_pickup" => "Your completed return is ready for pickup."
    }.freeze
    BLOCKED_STATUSES = %w[infected error].freeze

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
      {
        id: tax_return.id, tax_year: tax_return.tax_year, return_type: tax_return.return_type,
        form_type: tax_return.form_type, jurisdiction: tax_return.jurisdiction,
        filing_status: tax_return.filing_status, signature_status: tax_return.signature_status,
        documents_enabled: tax_return.documents_enabled,
        received_at: tax_return.received_at&.iso8601, completed_at: tax_return.completed_at&.iso8601,
        current_stage: (stage_payload(current) if current),
        progress: progress(current),
        action_items: action_items(tax_return, current, counts[:portal_upload_received]),
        documents: counts.except(:portal_upload_received)
      }
    end

    private

    def stages
      @stages ||= TaxWorkflowStage.for_organization(@organization_id).active.ordered.to_a
    end

    def stage_payload(stage)
      { id: stage.id, name: stage.name, description: stage.description, color: stage.color,
        portal_action_kind: stage.portal_action_kind, is_terminal: stage.is_terminal }
    end

    # Each active stage in order: complete before the current one, current,
    # then upcoming. A return without a visible stage shows every step upcoming.
    def progress(current)
      index = current && stages.index(current)
      stages.each_with_index.map do |stage, position|
        state = if index.nil? || position > index then "upcoming"
        elsif position == index then "current"
        else "complete"
        end
        { id: stage.id, name: stage.name, color: stage.color, state: state }
      end
    end

    def action_items(tax_return, current, portal_upload_received)
      kind = current&.portal_action_kind
      return [] unless ACTION_ITEMS.key?(kind)

      return [ { kind: kind, message: ACTION_ITEMS.fetch(kind) } ] unless kind == "documents_needed"

      upload_allowed = tax_return.documents_enabled && @can_upload
      if portal_upload_received
        # A saved upload records receipt, but there is no per-document checklist to mark complete.
        return [ { kind: "documents_received", upload_allowed: upload_allowed,
          message: "We received an upload for this return. Your tax preparer can tell you if anything else is needed." } ]
      end

      [ { kind: kind, message: ACTION_ITEMS.fetch(kind), upload_allowed: upload_allowed } ]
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
