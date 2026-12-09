# frozen_string_literal: true

# The date from which Payroll's own time is the authority for practice
# profitability (p2.07): company-wide, for one Tax user, or for one
# time-only contributor. Before it Tax's Work Hours feed counts; on and after
# it Payroll's work lines and time-only entries do. Kept as recorded; the
# only change is retiring it with a reason (database guard).
class TimekeepingTimeAuthorityBoundary < ApplicationRecord
  SUBJECT_KINDS = %w[company tax_user time_only_user].freeze
  STATUSES = %w[active retired].freeze
  MAX_REASON = 500

  belongs_to :company
  belongs_to :user, optional: true
  belongs_to :set_by_user, class_name: "User"
  belongs_to :retired_by_user, class_name: "User", optional: true

  scope :active, -> { where(status: "active") }

  validates :subject_kind, inclusion: { in: SUBJECT_KINDS }
  validates :status, inclusion: { in: STATUSES }
  validates :effective_on, presence: true
  validates :reason, presence: true, length: { maximum: MAX_REASON }

  def as_json_for_report
    {
      id: id,
      subject_kind: subject_kind,
      tax_user_id: tax_user_id,
      user_id: user_id,
      effective_on: effective_on.iso8601,
      status: status,
      reason: reason,
      set_by: set_by_user&.name.presence || set_by_user&.email,
      set_at: created_at&.iso8601,
      retired_by: retired_by_user && (retired_by_user.name.presence || retired_by_user.email),
      retired_at: retired_at&.iso8601,
      retire_reason: retire_reason
    }
  end
end
