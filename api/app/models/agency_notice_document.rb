# frozen_string_literal: true

class AgencyNoticeDocument < ApplicationRecord
  ROLES = %w[
    notice_copy
    response_packet
    agency_receipt
    supporting_evidence
  ].freeze

  belongs_to :company
  belongs_to :agency_notice, inverse_of: :notice_documents
  belongs_to :client_document
  belongs_to :attached_event, class_name: "AgencyNoticeEvent"
  belongs_to :attached_by, class_name: "User"

  validates :role, inclusion: { in: ROLES }
  validates :client_document_id, uniqueness: { scope: %i[company_id agency_notice_id], message: "is already linked to this notice" }
  validates :attached_event_id, uniqueness: { scope: :company_id }
  validate :tenant_and_document_consistency

  before_update do
    raise ActiveRecord::ReadOnlyRecord, "Agency notice document links are immutable"
  end

  private

  def tenant_and_document_consistency
    if agency_notice && agency_notice.company_id != company_id
      errors.add(:agency_notice, "must belong to the same company")
    end
    if attached_event
      if attached_event.company_id != company_id ||
          attached_event.agency_notice_id != agency_notice_id ||
          attached_event.client_document_id != client_document_id ||
          attached_event.event_type != "document_attached"
        errors.add(:attached_event, "must be a matching document_attached event for this notice and document")
      end
    end
    if client_document
      if client_document.company_id != company_id
        errors.add(:client_document, "must belong to the same company")
      elsif client_document.archived?
        errors.add(:client_document, "must be active and unarchived")
      elsif ClientDocumentScanner::BLOCKED_STATUSES.include?(client_document.scan_status)
        errors.add(:client_document, "cannot use a file with blocked scan status")
      end
    end
  end
end
