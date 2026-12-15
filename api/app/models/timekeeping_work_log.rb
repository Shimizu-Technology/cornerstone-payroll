# frozen_string_literal: true

# One split of a completed clock session, or one Log my day submission, for
# practice costing (p2.03). Every change appends a revision with its own lines;
# current_revision_number names the lines in force. Pay is untouched: worked
# time stays on the shift.
class TimekeepingWorkLog < ApplicationRecord
  KINDS = %w[shift_split day_log].freeze
  REVIEW_STATUSES = %w[not_required pending approved].freeze

  belongs_to :company
  belongs_to :clock_subject, class_name: "TimekeepingClockSubject"
  belongs_to :employee
  belongs_to :shift, class_name: "TimekeepingShift", optional: true
  belongs_to :created_by_user, class_name: "User"
  belongs_to :reviewed_by_user, class_name: "User", optional: true

  has_many :revisions, class_name: "TimekeepingWorkLogRevision", foreign_key: :work_log_id, dependent: :restrict_with_error
  has_many :lines, class_name: "TimekeepingWorkLine", foreign_key: :work_log_id, dependent: :restrict_with_error

  validates :kind, inclusion: { in: KINDS }
  validates :review_status, inclusion: { in: REVIEW_STATUSES }
  validates :work_date, presence: true
  validates :total_minutes, numericality: { only_integer: true, greater_than_or_equal_to: 1, less_than_or_equal_to: 1440 }

  def shift_split?
    kind == "shift_split"
  end

  def day_log?
    kind == "day_log"
  end

  def current_revision
    revisions.find_by(revision_number: current_revision_number)
  end
end
