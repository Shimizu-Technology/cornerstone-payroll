# frozen_string_literal: true

# One transition, refusal or stale retry of a period ownership fence (p3.16,
# #889). Append-only: the database rejects updates, deletes and truncation.
class TimekeepingPeriodOwnershipFenceEvent < ApplicationRecord
  EVENT_TYPES = %w[
    activation_begun activation_completed activation_refused
    rollback_begun rollback_completed rollback_refused stale_generation_rejected
  ].freeze
  OUTCOMES = %w[applied refused].freeze
  REASON_MAX = 500

  belongs_to :company
  belongs_to :fence, class_name: "TimekeepingPeriodOwnershipFence", inverse_of: :events
  belongs_to :actor_user, class_name: "User"

  validates :event_type, inclusion: { in: EVENT_TYPES }
  validates :outcome, inclusion: { in: OUTCOMES }
  validates :reason, presence: true, length: { maximum: REASON_MAX }
  validates :request_id, presence: true

  before_destroy { throw(:abort) }

  scope :newest_first, -> { order(created_at: :desc, id: :desc) }

  def readonly?
    persisted?
  end
end
