# frozen_string_literal: true

class TimekeepingWorkChoiceRecord < ApplicationRecord
  belongs_to :company
  belongs_to :clock_subject, class_name: "TimekeepingClockSubject"
  belongs_to :employee
  belongs_to :worker_assignment, class_name: "TimekeepingWorkerAssignment"
  belongs_to :module_switch, class_name: "CompanyModuleSwitch"
  belongs_to :site, class_name: "TimekeepingSite"
  belongs_to :work_category, class_name: "TimekeepingWorkCategory"
  belongs_to :schedule, class_name: "TimekeepingSchedule", optional: true
  belongs_to :review_group, class_name: "TimekeepingReviewGroup", optional: true
  belongs_to :actor_user, class_name: "User"
  belongs_to :employee_account_link

  scope :recent_first, -> { order(recorded_at: :desc, id: :desc) }

  validates :site_name_snapshot, :work_category_name_snapshot, :recorded_at, :work_date, :timezone, presence: true
  validates :note, length: { maximum: 240 }, allow_nil: true
  validate :tenant_relations_match

  private

  def tenant_relations_match
    if clock_subject && company_id && (clock_subject.company_id != company_id || clock_subject.employee_id != employee_id)
      errors.add(:clock_subject, "must belong to the same company and employee")
    end
    if worker_assignment && company_id && worker_assignment.company_id != company_id
      errors.add(:worker_assignment, "must belong to the same company")
    end
    if site && company_id && site.company_id != company_id
      errors.add(:site, "must belong to the same company")
    end
    if work_category && company_id && work_category.company_id != company_id
      errors.add(:work_category, "must belong to the same company")
    end
  end
end
