# frozen_string_literal: true

# One request for a worker to complete a form (onboarding spec v5 §1, §10.3;
# v3 §5.1). Slice 2 opens W-9 requests; W-4 requests arrive with slice 5.
#
# Status is the request's own lifecycle. What the worker has done (opened,
# signed, in review) is read from the W-9 link, submission and review, never
# copied here. A resend after a revoke updates the open row (§10.2), because
# a worker has at most one open request per form.
#
# Rows are written only inside the company → employee lock
# (OnboardingFormRequests), and hold no contact details or taxpayer IDs.
class OnboardingFormRequest < ApplicationRecord
  FORM_KINDS = %w[w4 w9].freeze
  CHANNELS = %w[w9_link app_email app_code paper].freeze
  STATUSES = %w[open closed cancelled superseded].freeze
  # closed: the form arrived.
  CLOSE_REASONS = %w[signed paper_received].freeze
  # cancelled: someone stopped it, or the worker can no longer complete it.
  CANCEL_REASONS = %w[sender_cancelled intake_closed deactivated terminated reclassified].freeze

  belongs_to :company
  belongs_to :employee
  belongs_to :employee_w9_invite, optional: true
  belongs_to :employee_account_link, optional: true
  belongs_to :requested_by, class_name: "User"
  belongs_to :closed_by, class_name: "User", optional: true
  belongs_to :superseded_by, class_name: "OnboardingFormRequest", optional: true

  validates :form_kind, inclusion: { in: FORM_KINDS }
  validates :channel, inclusion: { in: CHANNELS }
  validates :status, inclusion: { in: STATUSES }
  validates :close_reason, inclusion: { in: CLOSE_REASONS }, allow_nil: true
  validates :cancel_reason, inclusion: { in: CANCEL_REASONS }, allow_nil: true
  validates :request_key, length: { in: 8..100 }
  validate :same_company_records

  scope :open_requests, -> { where(status: "open") }
  scope :w9, -> { where(form_kind: "w9") }
  scope :recent_first, -> { order(created_at: :desc, id: :desc) }

  def open?
    status == "open"
  end

  private

  def same_company_records
    if employee && employee.company_id != company_id
      errors.add(:employee, "must belong to the same company")
    end
    if employee_w9_invite && (employee_w9_invite.company_id != company_id || employee_w9_invite.employee_id != employee_id)
      errors.add(:employee_w9_invite, "must belong to the same worker")
    end
    if employee_account_link && (employee_account_link.company_id != company_id || employee_account_link.employee_id != employee_id)
      errors.add(:employee_account_link, "must belong to the same worker")
    end
  end
end
