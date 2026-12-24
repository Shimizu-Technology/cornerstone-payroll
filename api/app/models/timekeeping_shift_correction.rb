# frozen_string_literal: true

class TimekeepingShiftCorrection < ApplicationRecord
  DIGEST_PATTERN = /\A[0-9a-f]{64}\z/

  belongs_to :company
  belongs_to :clock_subject, class_name: "TimekeepingClockSubject"
  belongs_to :employee, optional: true
  belongs_to :shift, class_name: "TimekeepingShift"
  belongs_to :module_switch, class_name: "CompanyModuleSwitch"
  belongs_to :review_group, class_name: "TimekeepingReviewGroup"
  belongs_to :actor_user, class_name: "User"
  belongs_to :supersedes_correction, class_name: "TimekeepingShiftCorrection", optional: true

  scope :chronological, -> { order(revision_number: :asc, id: :asc) }
  scope :latest_first, -> { order(revision_number: :desc, id: :desc) }

  before_validation :assign_employee_from_subject
  # Marks and audits a correction to the reviewer's own shift (Timekeeping::SelfApproval).
  before_create { Timekeeping::SelfApproval.mark!(self) }
  after_create { Timekeeping::SelfApproval.audit!(self) }

  validates :revision_number, numericality: { only_integer: true, greater_than_or_equal_to: 1 }
  validates :corrected_clocked_in_at, :corrected_clocked_out_at, :corrected_clock_in_work_date,
    :corrected_clock_out_work_date, :corrected_workweek_started_on, :timezone, :reason,
    :action_key, :request_fingerprint, :recorded_at, presence: true
  validates :timezone, length: { maximum: 64 }
  validates :reason, length: { maximum: 1000 }
  validates :action_key, length: { maximum: 128 }
  validates :request_fingerprint, format: { with: DIGEST_PATTERN }
  validates :corrected_paid_break_seconds, :corrected_unpaid_break_seconds, :corrected_worked_seconds,
    numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  validate :lineage_consistent
  validate :unpaid_meal_intervals_is_list
  validate :interval_and_calendar_consistent
  validate :tenant_relations_match

  private

  def assign_employee_from_subject
    self.employee_id ||= clock_subject&.employee_id
  end

  def unpaid_meal_intervals_is_list
    return if corrected_unpaid_meal_intervals.is_a?(Array)

    errors.add(:corrected_unpaid_meal_intervals, "must be a list")
  end

  def lineage_consistent
    if revision_number == 1 && supersedes_correction_id.present?
      errors.add(:supersedes_correction, "must be blank for revision 1")
    elsif revision_number.to_i > 1 && supersedes_correction_id.blank?
      errors.add(:supersedes_correction, "must reference the prior correction revision")
    elsif supersedes_correction && supersedes_correction.revision_number != revision_number.to_i - 1
      errors.add(:supersedes_correction, "must reference the immediate prior correction revision")
    end
  end

  def interval_and_calendar_consistent
    if corrected_clocked_in_at && corrected_clocked_out_at
      if corrected_clocked_out_at < corrected_clocked_in_at
        errors.add(:corrected_clocked_out_at, "cannot be earlier than corrected_clocked_in_at")
      elsif corrected_worked_seconds &&
          corrected_worked_seconds > TimekeepingShift.rounded_interval_seconds(corrected_clocked_in_at, corrected_clocked_out_at)
        errors.add(:corrected_worked_seconds, "cannot exceed the corrected shift interval")
      end
    end
    if corrected_clock_in_work_date && corrected_clock_out_work_date && corrected_clock_out_work_date < corrected_clock_in_work_date
      errors.add(:corrected_clock_out_work_date, "cannot be earlier than corrected_clock_in_work_date")
    end
    if corrected_workweek_started_on && corrected_clock_in_work_date && corrected_workweek_started_on > corrected_clock_in_work_date
      errors.add(:corrected_workweek_started_on, "cannot be after corrected_clock_in_work_date")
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
    if supersedes_correction && (supersedes_correction.company_id != company_id || supersedes_correction.shift_id != shift_id)
      errors.add(:supersedes_correction, "must belong to the same company and shift")
    end
  end
end
