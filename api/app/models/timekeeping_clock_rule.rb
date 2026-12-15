# frozen_string_literal: true

# A company's scheduled clocking rules and hours alert thresholds (p3.02,
# #875). Companies without a row read the defaults through
# Timekeeping::ClockRules.for: each scheduled shift's own early window,
# unscheduled clock-ins allowed for review and no hours alerts.
class TimekeepingClockRule < ApplicationRecord
  MAX_EARLY_MINUTES = 120
  MAX_DAILY_ALERT_MINUTES = 24 * 60
  MAX_WEEKLY_ALERT_MINUTES = 7 * 24 * 60

  belongs_to :company
  belongs_to :updated_by_user, class_name: "User", optional: true

  validates :early_clock_in_minutes, numericality: { only_integer: true, greater_than_or_equal_to: 0, less_than_or_equal_to: MAX_EARLY_MINUTES },
    allow_nil: true
  validates :daily_alert_minutes, numericality: { only_integer: true, greater_than: 0, less_than_or_equal_to: MAX_DAILY_ALERT_MINUTES },
    allow_nil: true
  validates :weekly_alert_minutes, numericality: { only_integer: true, greater_than: 0, less_than_or_equal_to: MAX_WEEKLY_ALERT_MINUTES },
    allow_nil: true
  validates :schedule_required, inclusion: { in: [ true, false ] }
end
