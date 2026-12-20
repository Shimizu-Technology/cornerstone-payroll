# frozen_string_literal: true

class EmployeeW9ReviewRequest < ApplicationRecord
  STATUSES = %w[pending applied applied_for_pending_tin rejected superseded quarantined].freeze
  # A W-9 that reached the wrong person (onboarding spec v5 §8.4). Shown to
  # nobody afterwards except through staff incident access (W9Quarantine).
  QUARANTINED = "quarantined"

  belongs_to :company
  belongs_to :employee
  belongs_to :submission, class_name: "EmployeeW9Submission",
    foreign_key: :employee_w9_submission_id, inverse_of: :review_request
  belongs_to :reviewed_by, class_name: "User", optional: true
  belongs_to :quarantined_by, class_name: "User", optional: true

  validates :status, inclusion: { in: STATUSES }
  validates :review_reason_code, inclusion: { in: W9Digital::INVALID_REASONS.keys + [ W9Digital::QUARANTINE_REASON ] },
    allow_nil: true
  validates :review_notes, length: { maximum: 500 }, allow_nil: true
  validate :same_company_and_contractor
  validate :review_notes_must_not_contain_identifiers

  scope :pending, -> { where(status: "pending") }
  scope :not_quarantined, -> { where.not(status: QUARANTINED) }
  scope :quarantined, -> { where(status: QUARANTINED) }
  scope :applied_for_follow_up, -> { where(status: "applied_for_pending_tin") }
  scope :recent_first, -> { order(created_at: :desc, id: :desc) }

  def pending?
    status == "pending"
  end

  def quarantined?
    status == QUARANTINED
  end

  def applied_for_follow_up?
    status == "applied_for_pending_tin"
  end

  def follow_up_overdue?(on: PayrollBusinessClock.today)
    applied_for_follow_up? && tin_follow_up_due_on.present? && tin_follow_up_due_on < on
  end

  # Opening the review, marking it invalid, and the masked copy (onboarding
  # spec v5 §4, §6.3): staff with client configuration, or a client manager
  # ClientManagerPolicy allows to review W-9s. Never the signer's own login,
  # and never a reviewer whose own contractor record this is (the same check as
  # EmployeeChangeRequest#same_person_reviewer?).
  def reviewable_by?(actor)
    return false unless pending?
    return false unless Current.view_as_grant.nil?
    return false unless actor&.payroll_access_allowed? && actor.can_access_company?(company_id)
    return false unless staff_reviewer?(actor) || client_manager_reviewer?(actor)

    !same_person_reviewer?(actor)
  end

  # Apply also needs evidence a client manager can rely on. Staff can apply any
  # W-9 they can review. A client manager can apply a signed paper W-9, whose
  # scan is the evidence, or a W-9 that carries signer evidence (slice 4a);
  # until then every e-signed W-9 stays with staff (spec v5 §12, test 19).
  def approvable_by?(actor)
    reviewable_by?(actor) && (staff_reviewer?(actor) || client_manager_approval_evidence?(actor))
  end

  def staff_reviewer?(actor)
    StaffRolePolicy.allowed?(actor, :manage_client_configuration, company: company)
  end

  def client_manager_reviewer?(actor)
    ClientManagerPolicy.allowed?(actor, :review_w9, company: company)
  end

  # A paper W-9 is applied by confirming the profile matches the scan, so a
  # manager who can't open the scan (the signed-form uploads switch is off, or
  # they may not open full copies) leaves it to staff. Asked under the decision
  # locks with fresh reads (W9ReviewDecision#revalidate_actor!).
  def client_manager_approval_evidence?(actor)
    return false if submission.nil?
    if submission.paper_upload?
      return false unless ModuleSwitch.on?(company, EmployeeSignedFormUpload::SWITCH_KEY)

      return ClientManagerPolicy.allowed?(actor, :full_form_copy, company: company)
    end

    submission.signer_evidence_recorded?
  end

  def same_person_reviewer?(actor)
    signer_user_id = submission&.employee_account_link&.user_id
    return true if signer_user_id.present? && signer_user_id == actor.id
    return true if actor.client? && invite_sent_to?(actor)
    return false if employee.nil?

    # A client reviewer always gets the stronger check (email, name and the
    # identity history), whatever the lifecycle mode: a manager who is also a
    # contractor must not apply their own W-9.
    if actor.client? || CompanyFeatures.for(company).client_managed_employee_lifecycle?
      EmployeeProfileIdentity.own_record_for_client_managed?(employee, actor)
    else
      EmployeeProfileIdentity.own_record?(employee, actor)
    end
  end

  private

  def invite_sent_to?(actor)
    recipient = submission&.invite&.recipient_email
    recipient.present? && EmployeeProfileIdentity.normalized_email_match?(recipient, actor.email)
  end

  def same_company_and_contractor
    if employee.present?
      errors.add(:company, "must match the contractor company") unless employee.company_id == company_id
      errors.add(:employee, "must be a 1099 contractor") unless employee.contractor?
    end
    if submission.present? && (submission.company_id != company_id || submission.employee_id != employee_id)
      errors.add(:submission, "must belong to the same contractor and company")
    end
  end

  def review_notes_must_not_contain_identifiers
    return if review_notes.blank?

    HrTaskEvidence.reject_identifiers!(review_notes)
  rescue HrTaskWriter::Invalid => error
    errors.add(:review_notes, error.message)
  end
end
