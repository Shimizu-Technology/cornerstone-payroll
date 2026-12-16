# frozen_string_literal: true

# A worker's request to be away (#878). Records availability only: approving
# one never creates or changes a leave or PTO balance. Facts are immutable;
# every status change advances `version` and appends one
# TimekeepingLeaveRequestEvent, and the database refuses an approved request
# that overlaps a scheduled shift for the same worker.
class TimekeepingLeaveRequest < ApplicationRecord
  LEAVE_TYPES = %w[vacation sick personal unpaid bereavement other].freeze
  LEAVE_TYPE_LABELS = {
    "vacation" => "Vacation",
    "sick" => "Sick",
    "personal" => "Personal",
    "unpaid" => "Unpaid",
    "bereavement" => "Bereavement",
    "other" => "Other"
  }.freeze
  STATUSES = %w[pending approved declined cancelled].freeze
  ACTIVE_STATUSES = %w[pending approved].freeze

  belongs_to :company
  belongs_to :clock_subject, class_name: "TimekeepingClockSubject"
  belongs_to :employee
  belongs_to :requested_by_user, class_name: "User"
  belongs_to :decided_by_user, class_name: "User", optional: true
  belongs_to :cancelled_by_user, class_name: "User", optional: true

  has_many :events, -> { order(:version) }, class_name: "TimekeepingLeaveRequestEvent", foreign_key: :leave_request_id,
    inverse_of: :leave_request, dependent: :restrict_with_error

  scope :active, -> { where(status: ACTIVE_STATUSES) }
  scope :approved, -> { where(status: "approved") }
  scope :overlapping, ->(starts_at, ends_at) { where("starts_at < ? AND ends_at > ?", ends_at, starts_at) }

  def leave_type_label
    LEAVE_TYPE_LABELS.fetch(leave_type, leave_type.to_s.humanize)
  end

  def pending? = status == "pending"
  def approved? = status == "approved"
  def declined? = status == "declined"
  def cancelled? = status == "cancelled"
end
