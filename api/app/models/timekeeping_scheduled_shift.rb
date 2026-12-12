# frozen_string_literal: true

# One dated shift on the weekly schedule board. Facts are immutable; a
# scheduler clears a shift (with a reason) instead of editing or deleting it,
# and a shift that already has recorded work can never be cleared.
class TimekeepingScheduledShift < ApplicationRecord
  STATUSES = %w[scheduled cleared].freeze
  MAX_LENGTH = 24.hours

  belongs_to :company
  belongs_to :clock_subject, class_name: "TimekeepingClockSubject"
  belongs_to :employee
  belongs_to :preset, class_name: "TimekeepingSchedulePreset", optional: true
  belongs_to :created_by_user, class_name: "User"
  belongs_to :cleared_by_user, class_name: "User", optional: true

  has_many :attendances, class_name: "TimekeepingShiftAttendance", foreign_key: :scheduled_shift_id, dependent: :restrict_with_error

  scope :scheduled, -> { where(status: "scheduled") }
  scope :ordered, -> { order(:starts_at, :id) }

  validates :status, inclusion: { in: STATUSES }
  validates :work_date, :starts_at, :ends_at, presence: true
  validates :early_clock_in_minutes, numericality: { only_integer: true, greater_than_or_equal_to: 0, less_than_or_equal_to: 120 }
  validate :valid_window

  def scheduled?
    status == "scheduled"
  end

  def cleared?
    status == "cleared"
  end

  def earliest_clock_in_at
    starts_at - early_clock_in_minutes.minutes
  end

  def duration_seconds
    (ends_at - starts_at).to_i
  end

  private

  def valid_window
    return if starts_at.nil? || ends_at.nil?

    errors.add(:ends_at, "must be after the start time") if ends_at <= starts_at
    errors.add(:ends_at, "must be within 24 hours of the start time") if ends_at - starts_at > MAX_LENGTH
  end
end
