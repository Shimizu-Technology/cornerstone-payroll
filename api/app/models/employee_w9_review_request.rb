# frozen_string_literal: true

class EmployeeW9ReviewRequest < ApplicationRecord
  STATUSES = %w[pending applied applied_for_pending_tin rejected superseded].freeze

  belongs_to :company
  belongs_to :employee
  belongs_to :submission, -> { without_tin }, class_name: "EmployeeW9Submission",
    foreign_key: :employee_w9_submission_id, inverse_of: :review_request
  belongs_to :reviewed_by, class_name: "User", optional: true

  validates :status, inclusion: { in: STATUSES }
  validates :review_reason_code, inclusion: { in: W9Digital::INVALID_REASONS.keys }, allow_nil: true
  validates :review_notes, length: { maximum: 500 }, allow_nil: true
  validate :same_company_and_contractor
  validate :review_notes_must_not_contain_identifiers

  scope :pending, -> { where(status: "pending") }
  scope :applied_for_follow_up, -> { where(status: "applied_for_pending_tin") }
  scope :recent_first, -> { order(created_at: :desc, id: :desc) }

  def pending?
    status == "pending"
  end

  def applied_for_follow_up?
    status == "applied_for_pending_tin"
  end

  def follow_up_overdue?(on: PayrollBusinessClock.today)
    applied_for_follow_up? && tin_follow_up_due_on.present? && tin_follow_up_due_on < on
  end

  # Single shared authorization predicate governing Apply, Mark invalid, and
  # UI can_review (matching EmployeeChangeRequest#reviewable_by? in W4-3).
  def reviewable_by?(actor)
    return false unless pending?
    return false unless Current.view_as_grant.nil?
    return false unless actor&.payroll_access_allowed? && actor.can_access_company?(company_id)
    return false unless StaffRolePolicy.allowed?(actor, :manage_client_configuration, company: company)

    signer_user_id = submission&.employee_account_link&.user_id
    return false if signer_user_id.present? && signer_user_id == actor.id

    true
  end

  private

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
