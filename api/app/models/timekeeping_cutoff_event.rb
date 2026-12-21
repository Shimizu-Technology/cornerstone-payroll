# frozen_string_literal: true

# One operator change to a pay period's cutoff (p3.06, #879). Append-only.
class TimekeepingCutoffEvent < ApplicationRecord
  ACTIONS = %w[lock_now change reset].freeze
  REASON_MAX = 500

  belongs_to :company
  belongs_to :timekeeping_cutoff, inverse_of: :events
  belongs_to :pay_period
  # Native changes always have a user. A change carried from AIRE (p3.15, #888)
  # has one only when the AIRE actor maps to a Payroll user; otherwise it keeps
  # the actor's name as AIRE recorded it.
  belongs_to :actor_user, class_name: "User", optional: true
  belongs_to :external_carry_record, class_name: "ExternalWorkforceCutoffCarryRecord", optional: true

  validates :action, inclusion: { in: ACTIONS }
  validates :reason, presence: true, length: { maximum: REASON_MAX }
  validates :previous_cutoff_at, :cutoff_at, :policy_cutoff_at, :request_id, presence: true
  validates :notice_version, numericality: { only_integer: true, greater_than_or_equal_to: 1 }
  validates :external_actor_label, length: { maximum: 200 }
  validates :actor_kind, inclusion: { in: Timekeeping::ActorVisibility::KINDS }, allow_nil: true
  validate :one_actor_source

  before_destroy { throw(:abort) }

  scope :newest_first, -> { order(created_at: :desc, id: :desc) }

  def readonly?
    persisted?
  end

  def carried?
    external_carry_record_id.present?
  end

  def actor_name
    actor_user&.name.presence || external_actor_label.to_s
  end

  private

  def one_actor_source
    return if actor_user_id.present? || (carried? && external_actor_label.to_s.strip.present?)

    errors.add(:actor_user, "must be present")
  end
end
