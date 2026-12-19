# frozen_string_literal: true

# A worker's withdrawal of their own pending manual entry, or their request
# to change a pending completed shift (AP-6). Rows are never deleted; a
# pending change request is decided once (approved and applied as a shift
# correction, rejected, or cancelled when the worker withdraws the entry).
class TimekeepingShiftChangeRequest < ApplicationRecord
  KINDS = %w[withdrawal change].freeze
  STATUSES = %w[withdrawn pending approved rejected cancelled].freeze
  DIGEST_PATTERN = /\A[0-9a-f]{64}\z/
  ACTION_KEY_PATTERN = /\A[A-Za-z0-9._:-]{1,128}\z/

  belongs_to :company
  belongs_to :clock_subject, class_name: "TimekeepingClockSubject"
  belongs_to :employee
  belongs_to :shift, class_name: "TimekeepingShift"
  belongs_to :module_switch, class_name: "CompanyModuleSwitch"
  belongs_to :requested_by_user, class_name: "User"
  belongs_to :employee_account_link
  belongs_to :decided_by_user, class_name: "User", optional: true
  belongs_to :shift_correction, class_name: "TimekeepingShiftCorrection", optional: true

  scope :pending, -> { where(status: "pending") }
  scope :changes, -> { where(kind: "change") }
  scope :withdrawals, -> { where(kind: "withdrawal") }
  scope :latest_first, -> { order(requested_at: :desc, id: :desc) }

  validates :kind, inclusion: { in: KINDS }
  validates :status, inclusion: { in: STATUSES }
  validates :reason, presence: true, length: { maximum: 1000 }
  validates :action_key, format: { with: ACTION_KEY_PATTERN }
  validates :request_fingerprint, format: { with: DIGEST_PATTERN }
  validates :requested_at, presence: true
  validate :tenant_relations_match

  def withdrawal?
    kind == "withdrawal"
  end

  def change?
    kind == "change"
  end

  def pending?
    status == "pending"
  end

  private

  def tenant_relations_match
    if clock_subject && company_id && clock_subject.company_id != company_id
      errors.add(:clock_subject, "must belong to the same company")
    end
    if clock_subject && employee_id && clock_subject.employee_id != employee_id
      errors.add(:employee, "must match the clock subject")
    end
    if shift && (shift.company_id != company_id || shift.clock_subject_id != clock_subject_id)
      errors.add(:shift, "must belong to the same company and clock subject")
    end
  end
end
