# frozen_string_literal: true

class TimekeepingWorkChoiceRecord < ApplicationRecord
  belongs_to :company
  belongs_to :clock_subject, class_name: "TimekeepingClockSubject"
  belongs_to :employee
  belongs_to :shift, class_name: "TimekeepingShift"
  belongs_to :punch, class_name: "TimekeepingPunch"
  belongs_to :worker_assignment, class_name: "TimekeepingWorkerAssignment"
  belongs_to :module_switch, class_name: "CompanyModuleSwitch"
  belongs_to :site, class_name: "TimekeepingSite"
  belongs_to :work_category, class_name: "TimekeepingWorkCategory"
  belongs_to :schedule, class_name: "TimekeepingSchedule", optional: true
  belongs_to :review_group, class_name: "TimekeepingReviewGroup", optional: true
  belongs_to :actor_user, class_name: "User"
  belongs_to :employee_account_link

  scope :recent_first, -> { order(recorded_at: :desc, id: :desc) }

  validates :punch_type, inclusion: { in: %w[clock_in] }
  validates :capture_channel, inclusion: { in: %w[phone] }
  validates :client_action_key, presence: true, length: { maximum: 128 }
  validates :assignment_version, numericality: { only_integer: true, greater_than_or_equal_to: 1 }
  validates :site_name_snapshot, :work_category_name_snapshot, :recorded_at, :work_date, :timezone, presence: true
  validates :note, length: { maximum: 240 }, allow_nil: true
  validate :tenant_relations_match

  private

  def tenant_relations_match
    if clock_subject && company_id && (clock_subject.company_id != company_id || clock_subject.employee_id != employee_id)
      errors.add(:clock_subject, "must belong to the same company and employee")
    end
    if shift && (shift.company_id != company_id || shift.clock_subject_id != clock_subject_id)
      errors.add(:shift, "must belong to the same company and clock subject")
    end
    if punch && (punch.company_id != company_id || punch.clock_subject_id != clock_subject_id || punch.shift_id != shift_id || punch.punch_type != punch_type || punch.client_action_key != client_action_key)
      errors.add(:punch, "must match the same company, subject, shift, punch type, and action key")
    end
    if worker_assignment && company_id && (worker_assignment.company_id != company_id || worker_assignment.clock_subject_id != clock_subject_id || (assignment_version && worker_assignment.version != assignment_version))
      errors.add(:worker_assignment, "must match the same company, clock subject, and assignment version")
    end
    if site && company_id && site.company_id != company_id
      errors.add(:site, "must belong to the same company")
    end
    if work_category && company_id && work_category.company_id != company_id
      errors.add(:work_category, "must belong to the same company")
    end
  end
end
