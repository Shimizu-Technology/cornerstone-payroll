# frozen_string_literal: true

class TimekeepingShiftReviewDecision < ApplicationRecord
  REVIEW_STATUSES = %w[approved denied needs_correction].freeze
  OVERTIME_AUTHORIZATION_STATUSES = %w[not_applicable pending approved denied_unauthorized].freeze
  DIGEST_PATTERN = /\A[0-9a-f]{64}\z/

  belongs_to :company
  belongs_to :clock_subject, class_name: "TimekeepingClockSubject"
  belongs_to :employee, optional: true
  belongs_to :shift, class_name: "TimekeepingShift"
  belongs_to :module_switch, class_name: "CompanyModuleSwitch"
  belongs_to :review_group, class_name: "TimekeepingReviewGroup"
  belongs_to :actor_user, class_name: "User"
  belongs_to :supersedes_decision, class_name: "TimekeepingShiftReviewDecision", optional: true
  belongs_to :shift_correction, class_name: "TimekeepingShiftCorrection", optional: true

  scope :chronological, -> { order(decision_number: :asc, id: :asc) }
  scope :latest_first, -> { order(decision_number: :desc, id: :desc) }

  before_validation :assign_employee_from_subject
  before_validation :normalize_reason

  validates :decision_number, numericality: { only_integer: true, greater_than_or_equal_to: 1 }
  validates :target_source_revision, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  validates :review_status, inclusion: { in: REVIEW_STATUSES }
  validates :overtime_authorization_status, inclusion: { in: OVERTIME_AUTHORIZATION_STATUSES }
  validates :compensable_worked_seconds, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  validates :action_key, :request_fingerprint, :decided_at, presence: true
  validates :reason, presence: true, if: :reason_required?
  validates :reason, length: { maximum: 1000 }, allow_nil: true
  validates :action_key, length: { maximum: 128 }
  validates :request_fingerprint, format: { with: DIGEST_PATTERN }
  validate :lineage_consistent
  validate :source_revision_consistent
  validate :tenant_relations_match

  def self.reason_required_for?(review_status:, overtime_authorization_status:)
    review_status.to_s != "approved" || overtime_authorization_status.to_s == "denied_unauthorized"
  end

  def reason_required?
    self.class.reason_required_for?(
      review_status: review_status,
      overtime_authorization_status: overtime_authorization_status
    )
  end

  private

  def assign_employee_from_subject
    self.employee_id ||= clock_subject&.employee_id
  end

  def normalize_reason
    return unless reason.is_a?(String)

    stripped = reason.strip
    self.reason = stripped.empty? ? nil : stripped
  end

  def lineage_consistent
    if decision_number == 1 && supersedes_decision_id.present?
      errors.add(:supersedes_decision, "must be blank for decision 1")
    elsif decision_number.to_i > 1 && supersedes_decision_id.blank?
      errors.add(:supersedes_decision, "must reference the prior decision")
    elsif supersedes_decision && supersedes_decision.decision_number != decision_number.to_i - 1
      errors.add(:supersedes_decision, "must reference the immediate prior decision")
    end
  end

  def source_revision_consistent
    if target_source_revision.to_i.zero? && shift_correction_id.present?
      errors.add(:shift_correction, "must be blank when targeting revision 0")
    elsif target_source_revision.to_i.positive? && shift_correction_id.blank?
      errors.add(:shift_correction, "must reference the target correction revision")
    elsif shift_correction && shift_correction.revision_number != target_source_revision.to_i
      errors.add(:shift_correction, "must match target_source_revision")
    end
  end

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
    if module_switch && company_id && module_switch.company_id != company_id
      errors.add(:module_switch, "must belong to the same company")
    end
    if review_group && company_id && review_group.company_id != company_id
      errors.add(:review_group, "must belong to the same company")
    end
    if shift_correction && (shift_correction.company_id != company_id || shift_correction.shift_id != shift_id)
      errors.add(:shift_correction, "must belong to the same company and shift")
    end
    if supersedes_decision && (supersedes_decision.company_id != company_id || supersedes_decision.shift_id != shift_id)
      errors.add(:supersedes_decision, "must belong to the same company and shift")
    end
  end
end
