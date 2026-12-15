# frozen_string_literal: true

# One append-only step in a leave request's history: who did what, from which
# status to which, when, and why. Prior decisions are never rewritten.
class TimekeepingLeaveRequestEvent < ApplicationRecord
  EVENT_TYPES = %w[submitted cancelled cancellation_undone approved declined decision_undone decision_changed].freeze

  belongs_to :company
  belongs_to :leave_request, class_name: "TimekeepingLeaveRequest", inverse_of: :events
  belongs_to :actor_user, class_name: "User"

  def readonly?
    persisted?
  end
end
