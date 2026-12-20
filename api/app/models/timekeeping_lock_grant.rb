# frozen_string_literal: true

# One person's time-lock rights for one company (W-D), given by an
# organization admin. Having a row is never enough on its own:
# Timekeeping::LockAuthority rechecks the person, their role and their access
# to the company every time the right is used. Never deleted or rewritten, only
# revoked (TimekeepingLockGrantGuards).
class TimekeepingLockGrant < ApplicationRecord
  GRANTEE_KINDS = %w[staff client].freeze
  REASON_MAX = 500

  belongs_to :company
  belongs_to :user
  belongs_to :granted_by_user, class_name: "User"
  belongs_to :revoked_by_user, class_name: "User", optional: true

  scope :unrevoked, -> { where(revoked_at: nil) }
  scope :active, ->(now = Time.current) { unrevoked.where("expires_at IS NULL OR expires_at > ?", now) }

  validates :grantee_kind, inclusion: { in: GRANTEE_KINDS }
  validates :grant_reason, presence: true, length: { maximum: REASON_MAX }
  validates :granted_at, presence: true
  validates :revocation_reason, length: { maximum: REASON_MAX }
  validates :revoked_by_user_id, :revocation_reason, presence: true, if: :revoked?
  validates :revoked_by_user_id, :revocation_reason, absence: true, unless: :revoked?
  validates :expires_at, comparison: { greater_than: :granted_at }, if: -> { expires_at && granted_at }

  before_destroy { throw(:abort) }

  def revoked?
    revoked_at.present?
  end

  def expired?(now = Time.current)
    expires_at.present? && expires_at <= now
  end

  def status(now = Time.current)
    return "revoked" if revoked?

    expired?(now) ? "expired" : "active"
  end
end
