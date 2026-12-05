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
  belongs_to :attached_by, class_name: "User"

  validates :role, inclusion: { in: ROLES }
  validates :client_document_id, uniqueness: { scope: %i[company_id agency_notice_id], message: "is already linked to this notice" }
  validate :tenant_and_document_consistency

  private

  def tenant_and_document_consistency
    if persisted? && (company_id_changed? || agency_notice_id_changed? || client_document_id_changed?)
      errors.add(:base, "Agency notice document links cannot be retargeted")
    end
    if agency_notice && agency_notice.company_id != company_id
      errors.add(:agency_notice, "must belong to the same company")
    end
    if client_document
      if client_document.company_id != company_id
        errors.add(:client_document, "must belong to the same company")
      elsif new_record? && client_document.archived?
        errors.add(:client_document, "must be active and unarchived")
      elsif new_record? && ClientDocumentScanner::BLOCKED_STATUSES.include?(client_document.scan_status)
        errors.add(:client_document, "cannot use a file with blocked scan status")
      end
    end
  end
end
