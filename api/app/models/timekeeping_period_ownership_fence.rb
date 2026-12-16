# frozen_string_literal: true

# Which writer owns a company's pay periods from native_effective_on onward
# (p3.16, #889). One row per company; the database enforces the state machine
# (see TimekeepingPeriodOwnershipFenceGuards). Without a row nothing changes.
class TimekeepingPeriodOwnershipFence < ApplicationRecord
  STATES = %w[legacy_only activating_native native_active rolling_back_to_legacy].freeze
  # States in which the external writer is closed for dated periods.
  ENFORCING_STATES = %w[activating_native native_active rolling_back_to_legacy].freeze

  belongs_to :company
  belongs_to :time_tracking_source, optional: true
  belongs_to :updated_by_user, class_name: "User"
  has_many :events, class_name: "TimekeepingPeriodOwnershipFenceEvent", foreign_key: :fence_id,
    inverse_of: :fence

  validates :state, inclusion: { in: STATES }
  validates :native_effective_on, presence: true
  validates :activation_generation, numericality: { only_integer: true, greater_than_or_equal_to: 0 }

  before_destroy { throw(:abort) }

  def enforcing?
    state.in?(ENFORCING_STATES)
  end
end
