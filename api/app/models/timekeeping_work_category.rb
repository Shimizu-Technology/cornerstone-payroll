# frozen_string_literal: true

class TimekeepingWorkCategory < ApplicationRecord
  STATUSES = %w[active archived].freeze

  belongs_to :company
  belongs_to :created_by_user, class_name: "User"
  belongs_to :archived_by_user, class_name: "User", optional: true

  has_many :worker_assignment_categories, class_name: "TimekeepingWorkerAssignmentCategory", foreign_key: :work_category_id, dependent: :restrict_with_error
  has_many :work_choice_records, class_name: "TimekeepingWorkChoiceRecord", foreign_key: :work_category_id, dependent: :restrict_with_error

  scope :active, -> { where(status: "active") }
  scope :archived, -> { where(status: "archived") }
  scope :ordered, -> { order(Arel.sql("CASE WHEN status = 'active' THEN 0 ELSE 1 END, lower(name) ASC, id ASC")) }

  before_validation :normalize_fields

  validates :name, presence: true, length: { maximum: 120 }
  validates :code, length: { maximum: 40 }, allow_nil: true
  validates :status, inclusion: { in: STATUSES }
  validate :archival_fields_consistent

  def active?
    status == "active"
  end

  def archived?
    status == "archived"
  end

  private

  def normalize_fields
    self.name = name.to_s.strip
    self.code = code.is_a?(String) ? code.strip.presence : nil
  end

  def archival_fields_consistent
    if active?
      errors.add(:archived_at, "must be blank while active") if archived_at.present?
      errors.add(:archived_by_user, "must be blank while active") if archived_by_user_id.present?
    elsif archived?
      errors.add(:archived_at, "must be present when archived") if archived_at.blank?
      errors.add(:archived_by_user, "must be present when archived") if archived_by_user_id.blank?
    end
  end
end
