# frozen_string_literal: true

# One mid-shift change of work category (p3.02, #875), by the worker on their
# phone or by an authorized reviewer recovering for them. Append-only: the
# shift stays one shift, and its category history is the clock-in choice
# followed by these switches in order.
class TimekeepingWorkCategorySwitch < ApplicationRecord
  CAPTURE_CHANNELS = %w[phone manual_recovery].freeze

  belongs_to :company
  belongs_to :clock_subject, class_name: "TimekeepingClockSubject"
  belongs_to :shift, class_name: "TimekeepingShift"
  belongs_to :employee
  belongs_to :from_work_category, class_name: "TimekeepingWorkCategory", optional: true
  belongs_to :to_work_category, class_name: "TimekeepingWorkCategory"
  belongs_to :actor_user, class_name: "User"
  belongs_to :employee_account_link, optional: true

  validates :capture_channel, inclusion: { in: CAPTURE_CHANNELS }
  validates :sequence_number, numericality: { only_integer: true, greater_than_or_equal_to: 1 }
  validates :switched_at, :work_date, :timezone, :to_work_category_name, :client_action_key, :request_fingerprint, presence: true
  validates :reason, presence: true, length: { maximum: 1000 }, if: -> { capture_channel == "manual_recovery" }
  validates :employee_account_link, presence: true, if: -> { capture_channel == "phone" }

  def readonly?
    persisted? || super
  end
end
