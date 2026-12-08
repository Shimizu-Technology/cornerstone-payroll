# frozen_string_literal: true

# One operator change to a pay period's cutoff (p3.06, #879). Append-only.
class TimekeepingCutoffEvent < ApplicationRecord
  ACTIONS = %w[lock_now change reset].freeze
  REASON_MAX = 500

  belongs_to :company
  belongs_to :timekeeping_cutoff, inverse_of: :events
  belongs_to :pay_period
  belongs_to :actor_user, class_name: "User"

  validates :action, inclusion: { in: ACTIONS }
  validates :reason, presence: true, length: { maximum: REASON_MAX }
  validates :previous_cutoff_at, :cutoff_at, :policy_cutoff_at, :request_id, presence: true
  validates :notice_version, numericality: { only_integer: true, greater_than_or_equal_to: 1 }

  before_destroy { throw(:abort) }

  scope :newest_first, -> { order(created_at: :desc, id: :desc) }

  def readonly?
    persisted?
  end
end
