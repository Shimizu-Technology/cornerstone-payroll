# frozen_string_literal: true

# One W-4 or W-9 invite to one worker (onboarding spec v6 §2.3), sent alone from the
# tracker or as part of a batch. It holds no address: the invite always goes to
# the email on file. The tracker's request line reads the latest one.
class OnboardingFormSend < ApplicationRecord
  # app_request: an email to a worker who already uses the app. w9_link: a
  # bulk W-9 send's emailed Form W-9 link (employee_w9_invite). w4_link: an
  # emailed, login-free W-4 link (employee_w4_invite).
  CHANNELS = %w[invite resend app_request w9_link w4_link].freeze
  # w9_required: a bulk W-9 send.
  WORDINGS = %w[please_complete optional_update redo_requested exempt_renewal w9_required].freeze
  FORM_KINDS = %w[w4 w9].freeze
  # revoke_pending: the batch was cancelled and this invite's link still has
  # to be closed; OnboardingForms::CancelRevocation retries it. revoke_failed:
  # it gave up, so the invite may still be open. The tracker and the batch
  # show both.
  STATUSES = %w[queued sent failed skipped cancelled revoke_pending revoked revoke_failed].freeze

  belongs_to :company
  belongs_to :employee
  belongs_to :batch, class_name: "OnboardingFormBatch", foreign_key: :onboarding_form_batch_id, optional: true,
    inverse_of: :sends
  belongs_to :employee_account_link, optional: true
  belongs_to :employee_w9_invite, optional: true
  belongs_to :employee_w4_invite, optional: true
  belongs_to :sent_by, class_name: "User"

  validates :channel, inclusion: { in: CHANNELS }, allow_nil: true
  validates :wording, inclusion: { in: WORDINGS }
  validates :form_kind, inclusion: { in: FORM_KINDS }
  validates :status, inclusion: { in: STATUSES }
  validates :message, length: { maximum: 500 }, allow_nil: true
  validate :same_company_records

  scope :latest_first, -> { order(created_at: :desc, id: :desc) }
  scope :revoke_pending, -> { where(status: "revoke_pending") }

  private

  def same_company_records
    errors.add(:employee, "must belong to the same company") if employee && employee.company_id != company_id
    if employee_account_link && (employee_account_link.company_id != company_id || employee_account_link.employee_id != employee_id)
      errors.add(:employee_account_link, "must belong to the same worker")
    end
    if employee_w9_invite && (employee_w9_invite.company_id != company_id || employee_w9_invite.employee_id != employee_id)
      errors.add(:employee_w9_invite, "must belong to the same worker")
    end
    if employee_w4_invite && (employee_w4_invite.company_id != company_id || employee_w4_invite.employee_id != employee_id)
      errors.add(:employee_w4_invite, "must belong to the same worker")
    end
  end
end
