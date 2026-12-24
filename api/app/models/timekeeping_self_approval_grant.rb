# frozen_string_literal: true

# One approver's permission to review, send back and correct their own shifts
# for one company, given by staff with Client management access
# (Timekeeping::SelfApprovalGrants). Without an unrevoked row, the approver
# can't touch their own time, as before. Never deleted or rewritten, only
# revoked (TimekeepingSelfApprovalGrantGuards).
class TimekeepingSelfApprovalGrant < ApplicationRecord
  REASON_MAX = 500

  belongs_to :company
  belongs_to :user
  belongs_to :granted_by_user, class_name: "User"
  belongs_to :revoked_by_user, class_name: "User", optional: true

  scope :active, -> { where(revoked_at: nil) }

  validates :grant_reason, presence: true, length: { maximum: REASON_MAX }
  validates :granted_at, presence: true
  validates :revocation_reason, length: { maximum: REASON_MAX }
  validates :revoked_by_user_id, :revocation_reason, presence: true, if: :revoked?
  validates :revoked_by_user_id, :revocation_reason, absence: true, unless: :revoked?

  before_destroy { throw(:abort) }

  def revoked?
    revoked_at.present?
  end
end
