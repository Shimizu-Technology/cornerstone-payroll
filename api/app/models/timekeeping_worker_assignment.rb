# frozen_string_literal: true

class TimekeepingWorkerAssignment < ApplicationRecord
  STATUSES = %w[active superseded].freeze

  belongs_to :company
  belongs_to :clock_subject, class_name: "TimekeepingClockSubject"
  belongs_to :employee
  belongs_to :schedule, class_name: "TimekeepingSchedule", optional: true
  belongs_to :review_group, class_name: "TimekeepingReviewGroup", optional: true
  belongs_to :assigned_by_user, class_name: "User"
  belongs_to :superseded_by_user, class_name: "User", optional: true

  has_many :assignment_sites, class_name: "TimekeepingWorkerAssignmentSite", foreign_key: :worker_assignment_id, dependent: :restrict_with_error
  has_many :sites, through: :assignment_sites, source: :site
  has_many :assignment_categories, class_name: "TimekeepingWorkerAssignmentCategory", foreign_key: :worker_assignment_id, dependent: :restrict_with_error
  has_many :work_categories, through: :assignment_categories, source: :work_category
  has_many :work_choice_records, class_name: "TimekeepingWorkChoiceRecord", foreign_key: :worker_assignment_id, dependent: :restrict_with_error

  scope :active, -> { where(status: "active") }
  scope :recent_first, -> { order(version: :desc, id: :desc) }

  validates :status, inclusion: { in: STATUSES }
  validates :version, numericality: { only_integer: true, greater_than_or_equal_to: 1 }
  validates :assigned_at, presence: true
  validate :tenant_relations_match
  validate :lifecycle_fields_consistent

  def active?
    status == "active"
  end

  def superseded?
    status == "superseded"
  end

  private

  def tenant_relations_match
    if clock_subject && company_id && (clock_subject.company_id != company_id || clock_subject.employee_id != employee_id)
      errors.add(:clock_subject, "must belong to the same company and employee")
    end
    if schedule && company_id && schedule.company_id != company_id
      errors.add(:schedule, "must belong to the same company")
    end
    if review_group && company_id && review_group.company_id != company_id
      errors.add(:review_group, "must belong to the same company")
    end
  end

  def lifecycle_fields_consistent
    if active?
      errors.add(:superseded_at, "must be blank while active") if superseded_at.present?
      errors.add(:superseded_by_user, "must be blank while active") if superseded_by_user_id.present?
    elsif superseded?
      errors.add(:superseded_at, "must be present when superseded") if superseded_at.blank?
      errors.add(:superseded_by_user, "must be present when superseded") if superseded_by_user_id.blank?
    end
  end
end
