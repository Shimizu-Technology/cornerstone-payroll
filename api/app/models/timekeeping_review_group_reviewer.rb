# frozen_string_literal: true

class TimekeepingReviewGroupReviewer < ApplicationRecord
  STATUSES = %w[active revoked].freeze

  belongs_to :company
  belongs_to :review_group, class_name: "TimekeepingReviewGroup"
  belongs_to :user
  belongs_to :assigned_by_user, class_name: "User"
  belongs_to :revoked_by_user, class_name: "User", optional: true

  scope :active, -> { where(status: "active") }
  scope :revoked, -> { where(status: "revoked") }

  validates :status, inclusion: { in: STATUSES }
  validates :assigned_at, presence: true
  validate :tenant_relations_match
  validate :lifecycle_fields_consistent

  def active?
    status == "active"
  end

  def revoked?
    status == "revoked"
  end

  private

  def tenant_relations_match
    if review_group && company_id && review_group.company_id != company_id
      errors.add(:review_group, "must belong to the same company")
    end
  end

  def lifecycle_fields_consistent
    if active?
      errors.add(:revoked_at, "must be blank while active") if revoked_at.present?
      errors.add(:revoked_by_user, "must be blank while active") if revoked_by_user_id.present?
    elsif revoked?
      errors.add(:revoked_at, "must be present when revoked") if revoked_at.blank?
      errors.add(:revoked_by_user, "must be present when revoked") if revoked_by_user_id.blank?
    end
  end
end
