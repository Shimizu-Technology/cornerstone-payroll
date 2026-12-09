# frozen_string_literal: true

# Time a time-only contributor submitted for costing. Append-only, never pay.
class TimekeepingTimeOnlyEntry < ApplicationRecord
  belongs_to :company
  belongs_to :grant, class_name: "TimekeepingTimeOnlyGrant"
  belongs_to :user

  validates :work_date, :submitted_at, :action_key, :request_fingerprint, presence: true
  validates :minutes, numericality: { only_integer: true, greater_than_or_equal_to: 1, less_than_or_equal_to: 1440 }
  validates :description, presence: true, length: { maximum: 500 }
end
