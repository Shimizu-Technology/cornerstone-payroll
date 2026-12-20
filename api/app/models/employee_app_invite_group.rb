# frozen_string_literal: true

# A company's group of employee app email invites and how far it got.
# EmployeeAppInviteBatch runs it; nothing else writes here. The database keeps
# one open group per company and one row per request key.
class EmployeeAppInviteGroup < ApplicationRecord
  belongs_to :company
  belongs_to :started_by_user, class_name: "User", optional: true
  has_many :results, class_name: "EmployeeAppInviteGroupResult", dependent: :restrict_with_exception

  validates :operation, inclusion: { in: %w[invite resend] }
  validates :queued_audit_log_id, :request_key, :started_at, :employee_ids, presence: true

  scope :open, -> { where(finished_at: nil, superseded_at: nil) }
end
