# frozen_string_literal: true

# One approver reminder for one cutoff and reminder day (p3.06, #879), or the
# last one four hours before it (W-D; days_before 0). The unique index on (company, pay period, cutoff time, days before, recipient)
# keeps a retried job from sending it twice.
class TimekeepingCutoffReminderDelivery < ApplicationRecord
  STATUSES = %w[pending sent captured refused skipped failed].freeze
  DAY = "day"
  FOUR_HOUR = "four_hour"
  DAYS_BEFORE = { DAY => [ 1, 2 ], FOUR_HOUR => [ 0 ] }.freeze
  DELIVERED = %w[sent captured].freeze
  MAX_ATTEMPTS = 3
  # A send in flight is a pending row with attempts > 0 (the claim bumps
  # attempts and updated_at before the provider is called). If the worker
  # dies mid-send the row is claimable again after this long, and the
  # provider's idempotency key deduplicates the retry.
  LEASE = 10.minutes

  belongs_to :company
  belongs_to :pay_period
  belongs_to :recipient_user, class_name: "User"

  validates :status, inclusion: { in: STATUSES }
  validates :reminder_kind, inclusion: { in: DAYS_BEFORE.keys }
  validates :days_before, inclusion: { in: ->(row) { DAYS_BEFORE.fetch(row.reminder_kind, []) } }
  validates :cutoff_at, presence: true
  validates :pending_shift_count, numericality: { only_integer: true, greater_than: 0 }

  # Rows a worker may claim now: never tried, failed, or leased and abandoned.
  scope :claimable, lambda { |now|
    where("attempts < ?", MAX_ATTEMPTS)
      .where("status = 'failed' OR (status = 'pending' AND (attempts = 0 OR updated_at < ?))", now - LEASE)
  }

  before_destroy { throw(:abort) }
end
