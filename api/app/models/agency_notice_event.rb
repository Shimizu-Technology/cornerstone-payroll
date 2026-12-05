# frozen_string_literal: true

class AgencyNoticeEvent < ApplicationRecord
  EVENT_TYPES = %w[
    created
    assigned
    note_added
    document_attached
    document_unlinked
    status_changed
    response_recorded
    resolved
    reopened
  ].freeze

  belongs_to :company
  belongs_to :agency_notice, inverse_of: :events
  belongs_to :actor, class_name: "User"
  belongs_to :client_document, optional: true

  validates :event_type, inclusion: { in: EVENT_TYPES }
  validates :occurred_at, presence: true
  validate :tenant_consistency

  before_update do
    raise ActiveRecord::ReadOnlyRecord, "Agency notice events are append-only"
  end

  before_destroy do
    raise ActiveRecord::ReadOnlyRecord, "Agency notice events are append-only"
  end

  private

  def tenant_consistency
    if agency_notice && agency_notice.company_id != company_id
      errors.add(:agency_notice, "must belong to the same company")
    end
    if client_document && client_document.company_id != company_id
      errors.add(:client_document, "must belong to the same company")
    end
  end
end
