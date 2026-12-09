# frozen_string_literal: true

# "I'm going home now" after a clock-in that didn't save (spec 8.1 M10,
# 8.10). Writes no shift or punch; append-only.
class TimekeepingKioskLeavingReport < ApplicationRecord
  belongs_to :company
  belongs_to :kiosk_device, class_name: "TimekeepingKioskDevice"
  belongs_to :kiosk_session, class_name: "TimekeepingKioskSession"
  belongs_to :clock_subject, class_name: "TimekeepingClockSubject"
  belongs_to :employee
  belongs_to :intent, class_name: "TimekeepingKioskActionIntent", inverse_of: :leaving_report

  validates :action_key, :reported_at, presence: true
end
