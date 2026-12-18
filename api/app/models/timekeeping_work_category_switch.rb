# frozen_string_literal: true

# One mid-shift change of work category (p3.02, #875), by the worker on their
# phone or the shared kiosk (AP-2), or by an authorized reviewer recovering
# for them. A kiosk row names its tablet and the worker's kiosk session and
# no user; every other row names the user who recorded it. Append-only: the
# shift stays one shift, and its category history is the clock-in choice
# followed by these switches in order.
class TimekeepingWorkCategorySwitch < ApplicationRecord
  CAPTURE_CHANNELS = %w[phone manual_recovery kiosk].freeze

  belongs_to :company
  belongs_to :clock_subject, class_name: "TimekeepingClockSubject"
  belongs_to :shift, class_name: "TimekeepingShift"
  belongs_to :employee
  belongs_to :from_work_category, class_name: "TimekeepingWorkCategory", optional: true
  belongs_to :to_work_category, class_name: "TimekeepingWorkCategory"
  belongs_to :actor_user, class_name: "User", optional: true
  belongs_to :employee_account_link, optional: true
  belongs_to :kiosk_device, class_name: "TimekeepingKioskDevice", optional: true
  belongs_to :kiosk_session, class_name: "TimekeepingKioskSession", optional: true

  validates :capture_channel, inclusion: { in: CAPTURE_CHANNELS }
  validates :sequence_number, numericality: { only_integer: true, greater_than_or_equal_to: 1 }
  validates :switched_at, :work_date, :timezone, :to_work_category_name, :client_action_key, :request_fingerprint, presence: true
  validates :reason, presence: true, length: { maximum: 1000 }, if: -> { capture_channel == "manual_recovery" }
  validates :employee_account_link, presence: true, if: -> { capture_channel == "phone" }
  validates :kiosk_device, :kiosk_session, presence: true, if: -> { capture_channel == "kiosk" }
  validates :actor_user, :employee_account_link, absence: true, if: -> { capture_channel == "kiosk" }
  validates :actor_user, presence: true, unless: -> { capture_channel == "kiosk" }
  validates :kiosk_device, :kiosk_session, absence: true, unless: -> { capture_channel == "kiosk" }

  def readonly?
    persisted? || super
  end
end
