# frozen_string_literal: true

# Append-only kiosk lockout evidence (spec 7.2): wrong PINs, pauses and
# manager unlocks. Counts start after the latest unlock that covers them. A
# manager's "Lock all" (AP-2) is a company pause with trigger manager_lock:
# it names the manager and a reason, and only Unlock all lifts it.
class TimekeepingKioskLockEvent < ApplicationRecord
  KINDS = %w[failure device_pause company_pause unlock].freeze
  SCOPES = %w[device company worker_code].freeze
  AUTOMATIC_TRIGGERS = %w[hourly_device daily_device hourly_company daily_company repeat_pause].freeze
  MANAGER_LOCK = "manager_lock"
  TRIGGERS = (AUTOMATIC_TRIGGERS + [ MANAGER_LOCK ]).freeze
  REASON_MAX = 1000

  belongs_to :company
  belongs_to :kiosk_device, class_name: "TimekeepingKioskDevice", optional: true
  belongs_to :actor_user, class_name: "User", optional: true

  scope :failures, -> { where(kind: "failure") }
  scope :unlocks, -> { where(kind: "unlock") }
  scope :device_pauses, -> { where(kind: "device_pause") }
  scope :company_pauses, -> { where(kind: "company_pause") }
  # The wrong-PIN pauses the daily budgets count; a manager lock is not one.
  scope :automatic, -> { where(trigger: nil).or(where.not(trigger: MANAGER_LOCK)) }

  validates :kind, inclusion: { in: KINDS }
  validates :scope, inclusion: { in: SCOPES }
  validates :trigger, inclusion: { in: TRIGGERS }, allow_nil: true
  validates :occurred_at, presence: true
  validates :reason, length: { maximum: REASON_MAX }, allow_nil: true

  def readonly?
    persisted?
  end

  def pause?
    kind.in?(%w[device_pause company_pause])
  end

  def manager_lock?
    trigger == MANAGER_LOCK
  end

  def in_force?(now)
    pause? && (requires_manager? || (paused_until.present? && paused_until > now))
  end
end
