# frozen_string_literal: true

# Staff review of one staged public intake submission (#987), run inside the
# organization's Tax staff scope and a transaction, on a submission the
# caller has locked FOR UPDATE and found pending review.
#
# Every outcome first revokes the upload token, so the visitor's token stops
# working the moment the review commits (the tax_intake_* policies refuse it
# in PostgreSQL too). Then:
#
# - approve_new! / keep_separate!: creates a new individual client from the
#   payload (bank details included) and that tax year's return.
# - merge!: locks the existing client FOR UPDATE and rechecks it is an
#   active individual client, fills its blank contact fields, replaces all
#   four bank fields together only when it has none or staff ask to replace
#   them, and uses (or creates) the client's individual return for that tax
#   year.
# - reject!: creates nothing and tombstones the live staged documents; the
#   caller removes their stored objects after commit. One the quarantine
#   cleanup already tombstoned is left to its leftover pass.
#
# Each moves bank numbers off the payload (scrubbed_payload) and, except a
# rejection, attaches the live, non-infected staged documents (locked) to the
# client and return. An infected upload stays unattached on the submission,
# and TaxReturnDocumentGuards refuses attaching one in PostgreSQL too.
class TaxIntakeReview
  class Refused < StandardError
    attr_reader :code

    def initialize(code, message)
      @code = code
      super(message)
    end
  end

  CONTACT_FIELDS = %w[phone mailing_address date_of_birth spouse_name spouse_dob filing_status].freeze
  BANK_ATTRIBUTES = %w[bank_routing_number bank_account_number bank_account_type wants_direct_deposit].freeze

  attr_reader :tax_client, :tax_return, :attached_document_ids, :discarded_document_ids, :discarded_keys, :bank_details_moved

  def initialize(submission:, organization:, reviewer:, now: Time.current)
    @submission = submission
    @organization = organization
    @reviewer = reviewer
    @now = now
    @attached_document_ids = []
    @discarded_document_ids = []
    @discarded_keys = []
    @bank_details_moved = false
  end

  def approve_new!
    create_client_and_finish!("approved_new")
  end

  def keep_separate!
    create_client_and_finish!("kept_separate")
  end

  def merge!(client, replace_bank_details: false)
    revoke!
    client.lock!
    if client.archived? || client.internal? || !client.individual?
      raise Refused.new("tax_intake_merge_target_invalid", "Merge into an active individual client")
    end

    attributes = CONTACT_FIELDS.each_with_object({}) do |field, values|
      values[field] = payload[field] if client.public_send(field).blank? && payload[field].present?
    end
    if staged_bank_details? && (replace_bank_details || client.bank_routing_number.blank? && client.bank_account_number.blank?)
      # All four together, so a partial staged set never pairs a new routing
      # number with the client's old account number.
      attributes.merge!(BANK_ATTRIBUTES.to_h { |field| [ field, payload[field] ] })
      attributes["wants_direct_deposit"] = payload["wants_direct_deposit"] == true
      @bank_details_moved = true
    end
    client.update!(attributes) if attributes.any?
    finish!("merged", client)
  end

  def reject!
    revoke!
    documents = staged_documents.live.lock.to_a
    @discarded_document_ids = documents.map(&:id)
    @discarded_keys = documents.flat_map { |document| [ document.storage_key, document.quarantine_key ] }.compact
    documents.each do |document|
      document.update!(deleted_at: @now, deleted_by: tenant_reviewer, client_visible: false)
    end
    @attached_document_ids = []
    @submission.update!(status: "rejected", reviewed_at: @now, reviewed_by: @reviewer, payload: @submission.scrubbed_payload)
    documents.map(&:id)
  end

  private

  def payload
    @submission.payload
  end

  def staged_bank_details?
    TaxIntakeSubmission::BANK_FIELDS.any? { |field| payload[field].present? }
  end

  def create_client_and_finish!(status)
    revoke!
    attributes = payload.slice(*TaxIntakePayload::CLIENT_FIELDS)
    @bank_details_moved = staged_bank_details?
    client = TaxClient.create!(organization: @organization, client_type: "individual", is_new_client: true, **attributes.symbolize_keys)
    finish!(status, client)
  end

  # Revokes the token first, on its own, so nothing after it can run against
  # an open token.
  def revoke!
    @submission.update!(upload_token_revoked_at: @now)
  end

  def finish!(status, client)
    @tax_client = client
    @tax_return = return_for(client)
    @submission.update!(status: status, tax_client: client, tax_return: @tax_return, reviewed_at: @now,
      reviewed_by: @reviewer, payload: @submission.scrubbed_payload)
    @attached_document_ids = staged_documents.live.where.not(scan_status: "infected").lock.pluck(:id)
    if @attached_document_ids.any?
      TaxReturnDocument.where(id: @attached_document_ids)
        .update_all(tax_client_id: client.id, tax_return_id: @tax_return.id, updated_at: @now)
    end
    client
  end

  def return_for(client)
    tax_year = Integer(payload["tax_year"] || (@now.year - 1))
    existing = TaxReturn.for_organization(@organization).where(tax_client_id: client.id, tax_year: tax_year,
      return_type: "individual").order(:id).first
    return existing if existing

    TaxReturn.transaction(requires_new: true) do
      TaxReturn.create!(organization: @organization, tax_client: client, tax_year: tax_year, return_type: "individual",
        source: "public_intake").tap { |created| TaxReturnWorkflowEvent.record_return_changes!(created, actor: @reviewer) }
    end
  rescue ActiveRecord::RecordNotUnique
    # Another review or staff edit created it first; use theirs.
    TaxReturn.for_organization(@organization).where(tax_client_id: client.id, tax_year: tax_year, return_type: "individual")
      .order(:id).first!
  end

  def staged_documents
    TaxReturnDocument.for_organization(@organization).staged.where(tax_intake_submission_id: @submission.id)
  end

  # deleted_by is pinned to the organization's own users; a platform admin
  # reviewing another organization is recorded on the submission only.
  def tenant_reviewer
    @reviewer if @reviewer&.organization_id == @organization.id
  end
end
