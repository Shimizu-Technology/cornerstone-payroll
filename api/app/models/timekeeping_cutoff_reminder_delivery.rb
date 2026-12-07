# frozen_string_literal: true

# One approver reminder for one cutoff and reminder day (p3.06, #879). The
# unique index on (company, pay period, cutoff time, days before, recipient)
# keeps a retried job from sending it twice.
class TimekeepingCutoffReminderDelivery < ApplicationRecord
  STATUSES = %w[pending sent captured refused skipped failed].freeze
  DELIVERED = %w[sent captured].freeze
  MAX_ATTEMPTS = 3

  belongs_to :company
  belongs_to :pay_period
  belongs_to :recipient_user, class_name: "User"

  validates :status, inclusion: { in: STATUSES }
  validates :days_before, inclusion: { in: [ 1, 2 ] }
  validates :cutoff_at, presence: true
  validates :pending_shift_count, numericality: { only_integer: true, greater_than: 0 }

  scope :deliverable, -> { where(status: %w[pending failed]).where("attempts < ?", MAX_ATTEMPTS) }

  before_destroy { throw(:abort) }
end
