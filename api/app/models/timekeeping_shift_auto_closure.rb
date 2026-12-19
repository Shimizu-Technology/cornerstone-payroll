# frozen_string_literal: true

# The system record of an open shift closed into review after it stayed open
# past the overdue threshold (p2.09). Append-only: the shift keeps its original
# clock-in, closes at the threshold mark and stays pending review; the record
# says the system, not a person, closed it.
class TimekeepingShiftAutoClosure < ApplicationRecord
  PRIOR_STATUSES = %w[working on_break].freeze

  belongs_to :company
  belongs_to :clock_subject, class_name: "TimekeepingClockSubject"
  belongs_to :shift, class_name: "TimekeepingShift"
  belongs_to :closed_break, class_name: "TimekeepingBreak", optional: true

  validates :prior_status, inclusion: { in: PRIOR_STATUSES }
  validates :threshold_seconds, numericality: { only_integer: true, greater_than_or_equal_to: 3600, less_than_or_equal_to: 86_400 }
  validates :worked_seconds, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  validates :original_clocked_in_at, :closed_at, :detected_at, :reason, presence: true
  validates :reason, length: { maximum: 1000 }
  validate :tenant_relations_match

  private

  def tenant_relations_match
    if shift && (shift.company_id != company_id || shift.clock_subject_id != clock_subject_id)
      errors.add(:shift, "must belong to the same company and clock subject")
    end
    if closed_break && (closed_break.company_id != company_id || closed_break.shift_id != shift_id)
      errors.add(:closed_break, "must belong to the same company and shift")
    end
  end
end
