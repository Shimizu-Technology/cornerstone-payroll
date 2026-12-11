# frozen_string_literal: true

# The firm's explicit authorization for a login to submit time for costing in
# one company (p2.01). It grants no employee record, pay, stubs or staff access.
class TimekeepingTimeOnlyGrant < ApplicationRecord
  STATUSES = %w[active revoked].freeze

  belongs_to :company
  belongs_to :user
  belongs_to :granted_by_user, class_name: "User"
  belongs_to :revoked_by_user, class_name: "User", optional: true

  has_many :entries, class_name: "TimekeepingTimeOnlyEntry", foreign_key: :grant_id, dependent: :restrict_with_error

  scope :active, -> { where(status: "active") }

  validates :status, inclusion: { in: STATUSES }
  validates :grant_reason, presence: true, length: { maximum: 500 }
  validates :granted_at, presence: true
  validates :revocation_reason, presence: true, length: { maximum: 500 }, if: -> { status == "revoked" }
  validates :revoked_at, :revoked_by_user_id, presence: true, if: -> { status == "revoked" }
  validates :revoked_at, :revoked_by_user_id, :revocation_reason, absence: true, if: :active?

  def active?
    status == "active"
  end
end
