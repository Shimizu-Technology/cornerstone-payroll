# frozen_string_literal: true

# Append-only history of one final pay rehearsal (p3.11).
class TimekeepingFinalPayRehearsalEvent < ApplicationRecord
  self.table_name = "timekeeping_final_pay_rehearsal_events"

  EVENT_TYPES = %w[calculated delivery_recorded dispute_opened worker_notice_recorded director_notice_recorded
    conceded_payment_recorded resolved].freeze

  belongs_to :company
  belongs_to :rehearsal, class_name: "TimekeepingFinalPayRehearsal", foreign_key: :final_pay_rehearsal_id,
    inverse_of: :events
  belongs_to :actor, class_name: "User"

  validates :event_type, inclusion: { in: EVENT_TYPES }
  validates :occurred_at, presence: true

  before_destroy { raise ActiveRecord::ReadOnlyRecord, "Final pay rehearsal events are append-only" }

  def readonly?
    persisted?
  end
end
