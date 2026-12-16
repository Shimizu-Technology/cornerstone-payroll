# frozen_string_literal: true

# Append-only record of a scheduled clock handoff readiness gate evaluation or
# rehearsal drill (p3.17, #890). Never authorizes disbursement or mutates live
# payroll (`disburses_money` is constrained to false at the database level).
class TimekeepingHandoffRehearsal < ApplicationRecord
  MODES = %w[readiness_check rehearsal_dry_run rehearsal_e2e].freeze
  OUTCOMES = %w[blocked cleared].freeze
  REASON_MAX = 500
  UUID_FORMAT = /\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/
  SHA256_FORMAT = /\A[0-9a-f]{64}\z/

  belongs_to :company
  belongs_to :fence, class_name: "TimekeepingPeriodOwnershipFence", optional: true
  belongs_to :actor_user, class_name: "User"
  has_many :items, -> { order(:id) }, class_name: "TimekeepingHandoffRehearsalItem",
    foreign_key: :rehearsal_id, inverse_of: :rehearsal, dependent: :restrict_with_error

  scope :newest_first, -> { order(created_at: :desc, id: :desc) }
  scope :cleared, -> { where(outcome: "cleared") }
  scope :blocked, -> { where(outcome: "blocked") }
  scope :for_effective_date, ->(date) { where(native_effective_on: date) }

  validates :request_id, format: { with: UUID_FORMAT }, uniqueness: { scope: :company_id }
  validates :mode, inclusion: { in: MODES }
  validates :rehearsal_only, inclusion: { in: [ true, false ] }
  validates :disburses_money, inclusion: { in: [ false ] }
  validates :native_effective_on, presence: true
  validates :fence_generation, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  validates :outcome, inclusion: { in: OUTCOMES }
  validates :blocking_count, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  validates :inventory_checksum, format: { with: SHA256_FORMAT }
  validates :clearance_digest, format: { with: SHA256_FORMAT }, allow_nil: true
  validates :reason, presence: true, length: { maximum: REASON_MAX }
  validate :outcome_matches_blocking_and_clearance
  validate :tenant_relations_match

  before_destroy { raise ActiveRecord::ReadOnlyRecord, "Clock handoff rehearsal records are append-only evidence" }

  def readonly?
    persisted?
  end

  def cleared?
    outcome == "cleared"
  end

  def blocked?
    outcome == "blocked"
  end

  private

  def outcome_matches_blocking_and_clearance
    if blocked? && blocking_count.to_i <= 0
      errors.add(:blocking_count, "must be positive when outcome is blocked")
    elsif cleared? && blocking_count.to_i != 0
      errors.add(:blocking_count, "must be zero when outcome is cleared")
    end

    if cleared? && clearance_digest.blank?
      errors.add(:clearance_digest, "must be present when outcome is cleared")
    elsif blocked? && clearance_digest.present?
      errors.add(:clearance_digest, "must be absent when outcome is blocked")
    end
  end

  def tenant_relations_match
    return unless fence && fence.company_id != company_id

    errors.add(:fence, "must belong to the same company")
  end
end
