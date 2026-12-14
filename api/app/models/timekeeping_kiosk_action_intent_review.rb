# frozen_string_literal: true

# A manager's Mark handled on a Didn't save entry (spec 8.8). Append-only,
# one per intent.
class TimekeepingKioskActionIntentReview < ApplicationRecord
  NOTE_MAX_LENGTH = 500

  belongs_to :company
  belongs_to :intent, class_name: "TimekeepingKioskActionIntent", inverse_of: :review
  belongs_to :actor_user, class_name: "User"

  validates :note, length: { maximum: NOTE_MAX_LENGTH }, allow_nil: true
end
