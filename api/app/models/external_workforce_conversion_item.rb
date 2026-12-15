# frozen_string_literal: true

# One source record's outcome in a conversion run (p3.13): the native record it
# became, or why it did not and who resolves it. The source checksum is kept
# beside the target; the snapshot record itself is never changed.
class ExternalWorkforceConversionItem < ApplicationRecord
  DISPOSITIONS = %w[converted skipped_existing unmatched failed].freeze
  OWNERS = %w[operator worker_mapping source_data engineering].freeze
  OPEN_DISPOSITIONS = %w[unmatched failed].freeze
  # The only native models a conversion writes; a target is never resolved from other names.
  TARGET_TYPES = %w[
    TimekeepingWorkCategory TimekeepingSite TimekeepingLocationPolicy TimekeepingClockSubject TimekeepingWorkerAssignmentCategory
    TimekeepingReviewGroup TimekeepingSchedulePreset TimekeepingScheduledShift TimekeepingLeaveRequest TimekeepingShift TimekeepingBreak
    TimekeepingShiftCorrection TimekeepingReviewBatch TimekeepingShiftReviewDecision
  ].freeze
  DONE_DISPOSITIONS = %w[converted skipped_existing].freeze

  belongs_to :company
  belongs_to :run, class_name: "ExternalWorkforceConversionRun", inverse_of: :items
  belongs_to :snapshot, class_name: "ExternalWorkforceSnapshot"
  belongs_to :source_record, class_name: "ExternalWorkforceSnapshotRecord"

  validates :disposition, inclusion: { in: DISPOSITIONS }
  validates :owner, inclusion: { in: OWNERS }, allow_nil: true
  validates :record_type, :source_id, :payload_sha256, presence: true

  scope :done, -> { where(disposition: DONE_DISPOSITIONS) }
  scope :open_items, -> { where(disposition: OPEN_DISPOSITIONS) }

  def done?
    disposition.in?(DONE_DISPOSITIONS)
  end

  def target
    return unless target_type && target_id

    return unless TARGET_TYPES.include?(target_type)

    target_type.constantize.find_by(id: target_id, company_id: company_id)
  end
end
