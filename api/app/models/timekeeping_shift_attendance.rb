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

  # A withdrawn manual entry (AP-6) no longer covers the scheduled shift it matched.
  scope :counted, -> do
    where("NOT EXISTS (SELECT 1 FROM timekeeping_shifts withdrawn_shift WHERE withdrawn_shift.id = timekeeping_shift_attendances.shift_id " \
      "AND withdrawn_shift.company_id = timekeeping_shift_attendances.company_id AND withdrawn_shift.status = 'withdrawn')")
  end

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
