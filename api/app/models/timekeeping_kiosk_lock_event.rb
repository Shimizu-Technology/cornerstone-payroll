# frozen_string_literal: true

# Append-only kiosk lockout evidence (spec 7.2): wrong PINs, pauses and
# manager unlocks. Counts start after the latest unlock that covers them.
class TimekeepingKioskLockEvent < ApplicationRecord
  KINDS = %w[failure device_pause company_pause unlock].freeze
  SCOPES = %w[device company worker_code].freeze
  TRIGGERS = %w[hourly_device daily_device hourly_company daily_company repeat_pause].freeze

  belongs_to :company
  belongs_to :kiosk_device, class_name: "TimekeepingKioskDevice", optional: true
  belongs_to :actor_user, class_name: "User", optional: true

  scope :failures, -> { where(kind: "failure") }
  scope :unlocks, -> { where(kind: "unlock") }
  scope :device_pauses, -> { where(kind: "device_pause") }
  scope :company_pauses, -> { where(kind: "company_pause") }

  validates :kind, inclusion: { in: KINDS }
  validates :scope, inclusion: { in: SCOPES }
  validates :trigger, inclusion: { in: TRIGGERS }, allow_nil: true
  validates :occurred_at, presence: true

  def readonly?
    persisted?
  end

  def pause?
    kind.in?(%w[device_pause company_pause])
  end

  def in_force?(now)
    pause? && (requires_manager? || (paused_until.present? && paused_until > now))
  end
end
