# frozen_string_literal: true

class EmployeeCredential < ApplicationRecord
  STATES = %w[active replaced waived inactive].freeze
  IDENTIFIER_LAST4_FORMAT = /\A[A-Za-z0-9]{1,4}\z/

  belongs_to :company
  belongs_to :employee
  belongs_to :company_credential_type
  belongs_to :module_switch, class_name: "CompanyModuleSwitch"
  belongs_to :client_document, optional: true
  belongs_to :verified_by, class_name: "User", optional: true
  belongs_to :recorded_by, class_name: "User"
  belongs_to :replaces_credential, class_name: "EmployeeCredential", optional: true
  has_one :replaced_by_credential, class_name: "EmployeeCredential", foreign_key: :replaces_credential_id,
    dependent: :restrict_with_error
  belongs_to :state_changed_by, class_name: "User", optional: true
  belongs_to :prior_termination_event, class_name: "EmployeeStatusEvent", optional: true

  before_validation :normalize_fields
  before_destroy :prevent_delete

  validates :issued_on, presence: true
  validates :state, inclusion: { in: STATES }
  validates :identifier_last4, format: { with: IDENTIFIER_LAST4_FORMAT, message: "must be 1 to 4 letters or numbers" },
    allow_nil: true
  validates :paper_location, length: { maximum: 500 }, allow_blank: true
  validates :note, length: { maximum: 1000 }, allow_blank: true
  validates :state_reason, length: { maximum: 500 }, allow_blank: true
  validate :expires_on_not_before_issued_on
  validate :state_reason_present_when_required
  validate :verification_pair_consistency
  validate :company_and_lineage_consistency
  validate :client_document_link_immutable, on: :update
  validate :client_document_eligible

  scope :active_state, -> { where(state: "active") }

  def active?
    state == "active"
  end

  def stale_after_termination?(latest_termination_event_id)
    active? && latest_termination_event_id.present? &&
      (prior_termination_event_id.nil? || prior_termination_event_id < latest_termination_event_id)
  end

  def days_until_expiry(as_of: PayrollBusinessClock.today)
    return nil unless expires_on

    (expires_on - as_of).to_i
  end

  def derived_status(as_of: PayrollBusinessClock.today)
    return state unless active?
    return "current" if expires_on.nil?

    days = days_until_expiry(as_of: as_of)
    return "expired" if days.negative?

    window = company_credential_type&.reminder_days&.max || 30
    days <= window ? "expiring_soon" : "current"
  end

  private

  def normalize_fields
    self.identifier_last4 = identifier_last4.is_a?(String) ? identifier_last4.strip.presence : identifier_last4
    self.paper_location = paper_location.is_a?(String) ? paper_location.strip.presence : paper_location
    self.note = note.is_a?(String) ? note.strip.presence : note
    self.state_reason = state_reason.is_a?(String) ? state_reason.strip.presence : state_reason
  end

  def expires_on_not_before_issued_on
    return if issued_on.blank? || expires_on.blank?
    return if expires_on >= issued_on

    errors.add(:expires_on, "cannot be before the issue date")
  end

  def state_reason_present_when_required
    return unless %w[waived inactive].include?(state) && state_reason.blank?

    errors.add(:state_reason, "is required when marking a credential #{state}")
  end

  def verification_pair_consistency
    if verified_by_id.present? != verified_at.present?
      errors.add(:verified_at, "must be set with a verifier")
    end
  end

  def company_and_lineage_consistency
    errors.add(:employee, "must belong to the same company") if employee && employee.company_id != company_id
    if company_credential_type && company_credential_type.company_id != company_id
      errors.add(:company_credential_type, "must belong to the same company")
    end
    errors.add(:module_switch, "must belong to the same company") if module_switch && module_switch.company_id != company_id
    if replaces_credential
      if replaces_credential.company_id != company_id ||
          replaces_credential.employee_id != employee_id ||
          replaces_credential.company_credential_type_id != company_credential_type_id
        errors.add(:replaces_credential, "must belong to the same employee and credential type")
      end
      errors.add(:replaces_credential, "cannot reference itself") if persisted? && replaces_credential_id == id
    end
    if prior_termination_event_id.present?
      event = prior_termination_event
      if event.nil?
        errors.add(:prior_termination_event, "was not found")
      else
        if event.company_id != company_id || event.employee_id != employee_id
          errors.add(:prior_termination_event, "must belong to the same employee and company")
        end
        if event.event_type != "terminated"
          errors.add(:prior_termination_event, "must be a termination event")
        end
      end
    end
  end

  def client_document_link_immutable
    return unless client_document_id_was.present? && will_save_change_to_client_document_id?

    errors.add(:client_document_id, "is immutable once linked; record a new credential row for corrections")
  end

  def client_document_eligible
    return unless client_document_id.present?
    return if persisted? && !will_save_change_to_client_document_id?

    doc = client_document
    return errors.add(:client_document, "was not found") unless doc
    return errors.add(:client_document, "must belong to the same company") if doc.company_id != company_id
    if doc.employee_id.present? && doc.employee_id != employee_id
      return errors.add(:client_document, "belongs to another employee")
    end
    return errors.add(:client_document, "is archived and cannot be linked") if doc.archived?

    ClientDocumentScanner.ensure_allowed!(doc, purpose: :download)
  rescue ClientDocumentScanner::Blocked => error
    errors.add(:client_document, error.message)
  end

  def prevent_delete
    errors.add(:base, "Credential history is retained and cannot be deleted")
    throw :abort
  end
end
