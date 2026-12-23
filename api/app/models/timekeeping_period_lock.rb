# frozen_string_literal: true

# A reviewed date range closed to routine time changes (p2.09). Only an
# audited unlock reopens it; a locked row is otherwise immutable and never
# deleted (TimekeepingPeriodLockGuards).
class TimekeepingPeriodLock < ApplicationRecord
  STATUSES = %w[locked unlocked].freeze
  DIGEST_PATTERN = /\A[0-9a-f]{64}\z/
  MAX_SPAN_DAYS = 366

  belongs_to :company
  belongs_to :locked_by_user, class_name: "User"
  belongs_to :unlocked_by_user, class_name: "User", optional: true

  scope :locked, -> { where(status: "locked") }
  scope :covering_range, ->(from, to) { where("starts_on <= ? AND ends_on >= ?", to, from) }

  validates :status, inclusion: { in: STATUSES }
  validates :starts_on, :ends_on, :lock_reason, :locked_at, :action_key, :request_fingerprint, presence: true
  validates :lock_reason, :unlock_reason, length: { maximum: 1000 }
  validates :action_key, :unlock_action_key, length: { maximum: 128 }
  validates :request_fingerprint, format: { with: DIGEST_PATTERN }
  validates :locked_by_kind, :unlocked_by_kind, inclusion: { in: Timekeeping::ActorVisibility::KINDS }, allow_nil: true
  validate :range_valid
  validate :lifecycle_fields_consistent

  def locked?
    status == "locked"
  end

  def covers?(date)
    date && starts_on <= date && ends_on >= date
  end

  private

  def range_valid
    return unless starts_on && ends_on

    errors.add(:ends_on, "cannot be before starts_on") if ends_on < starts_on
    errors.add(:ends_on, "cannot be more than #{MAX_SPAN_DAYS} days after starts_on") if (ends_on - starts_on).to_i > MAX_SPAN_DAYS
  end

  def lifecycle_fields_consistent
    unlock_fields = [ unlock_reason, unlocked_by_user_id, unlocked_at, unlock_action_key ]
    if locked?
      errors.add(:status, "cannot carry unlock details while locked") if unlock_fields.any?(&:present?)
    elsif unlock_fields.any?(&:blank?)
      errors.add(:status, "needs who unlocked it, when, why and the unlock action key")
    end
  end
end
