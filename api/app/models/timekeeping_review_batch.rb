# frozen_string_literal: true

class TimekeepingReviewBatch < ApplicationRecord
  STATUSES = %w[active undone].freeze
  REVIEW_STATUSES = %w[approved needs_correction].freeze
  DIGEST_PATTERN = /\A[0-9a-f]{64}\z/
  # AIRE's record of its own approvals, written by history conversion. Never
  # undone in Payroll (W-F design 2.5).
  CONVERTED_ACTOR_ROLE = "converted_external_history"

  belongs_to :company
  belongs_to :module_switch, class_name: "CompanyModuleSwitch"
  belongs_to :actor_user, class_name: "User"
  belongs_to :undone_by_user, class_name: "User", optional: true

  has_many :decisions, class_name: "TimekeepingShiftReviewDecision", foreign_key: :review_batch_id, dependent: :restrict_with_error

  scope :finalized, -> { where.not(finalized_at: nil) }
  scope :recent_first, -> { order(created_at: :desc, id: :desc) }

  validates :actor_role, presence: true, length: { maximum: 64 }
  validates :review_status, inclusion: { in: REVIEW_STATUSES }
  validates :status, inclusion: { in: STATUSES }
  validates :reason, presence: true, length: { maximum: 1000 }
  validates :action_key, presence: true, length: { maximum: 128 }
  validates :request_fingerprint, format: { with: DIGEST_PATTERN }
  validates :requested_count, :saved_count, :refused_count, :reverted_count, :preserved_count,
    numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  validate :lifecycle_consistent
  validate :tenant_relations_match

  def active?
    status == "active"
  end

  def undone?
    status == "undone"
  end

  def converted_history?
    actor_role == CONVERTED_ACTOR_ROLE
  end

  def reversible?
    active? && finalized_at.present? && review_status == "approved" && saved_count.positive? && !converted_history?
  end

  private

  def lifecycle_consistent
    if active?
      if undone_at.present? || undone_by_user_id.present? || undo_reason.present? ||
          undo_action_key.present? || undo_request_fingerprint.present?
        errors.add(:status, "active batch cannot include undo fields")
      end
    elsif undone?
      errors.add(:finalized_at, "must be present before undo") if finalized_at.blank?
      errors.add(:undone_at, "must be present when undone") if undone_at.blank?
      errors.add(:undone_by_user, "must be present when undone") if undone_by_user_id.blank?
      errors.add(:undo_reason, "must be present when undone") if undo_reason.blank? || undo_reason.length > 1000
      errors.add(:undo_action_key, "must be present when undone") if undo_action_key.blank? || undo_action_key.length > 128
      errors.add(:undo_request_fingerprint, "must be a valid SHA-256 hex digest") unless undo_request_fingerprint.to_s.match?(DIGEST_PATTERN)
    end
  end

  def tenant_relations_match
    return unless module_switch && company_id && module_switch.company_id != company_id

    errors.add(:module_switch, "must belong to the same company")
  end
end
