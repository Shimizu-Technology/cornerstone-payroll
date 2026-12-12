# frozen_string_literal: true

# Append-only attendance evidence captured when a shift starts: which
# scheduled shift it matched (if any), early/on-time/late status, and whether
# unscheduled work needs manager review under the worker's Flexible hours
# setting at that moment.
class TimekeepingShiftAttendance < ApplicationRecord
  STATUSES = %w[early on_time late unscheduled].freeze
  CAPTURE_CHANNELS = %w[phone staff_assisted worker_recovery].freeze

  belongs_to :company
  belongs_to :clock_subject, class_name: "TimekeepingClockSubject"
  belongs_to :shift, class_name: "TimekeepingShift"
  belongs_to :scheduled_shift, class_name: "TimekeepingScheduledShift", optional: true

  validates :attendance_status, inclusion: { in: STATUSES }
  validates :capture_channel, inclusion: { in: CAPTURE_CHANNELS }
  validates :clocked_in_at, presence: true

  def readonly?
    persisted?
  end

  def unscheduled?
    attendance_status == "unscheduled"
  end
end
