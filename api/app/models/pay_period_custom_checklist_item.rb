# frozen_string_literal: true

# One custom close-out checklist item for one committed pay run. Generated
# from the company's effective checklist on commit or corrective paycheck.
# completed_by_name keeps a readable record of who completed it even after
# completed_by_id is cleared.
class PayPeriodCustomChecklistItem < ApplicationRecord
  STATUSES = %w[pending completed cancelled].freeze
  PROOF_NOTES_MAX_LENGTH = 2_000

  belongs_to :company
  belongs_to :pay_period
  belongs_to :assignee, class_name: "User", optional: true
  belongs_to :completed_by, class_name: "User", optional: true

  validates :item_key, format: { with: CloseoutChecklists::Catalog::ITEM_KEY_FORMAT }
  validates :label, :category, presence: true
  validates :status, inclusion: { in: STATUSES }
  validates :auto_check_signal, inclusion: { in: CloseoutChecklists::Catalog::AUTO_CHECK_SIGNALS }
  validates :proof_notes, length: { maximum: PROOF_NOTES_MAX_LENGTH }
  validate :pay_period_matches_company
  validate :assignee_eligible

  scope :pending, -> { where(status: "pending") }
  scope :ordered, -> { order(:position, :id) }

  def pending?
    status == "pending"
  end

  def completed?
    status == "completed"
  end

  def cancelled?
    status == "cancelled"
  end

  private

  def pay_period_matches_company
    return unless pay_period

    errors.add(:pay_period, "must belong to the same company") if pay_period.company_id != company_id
  end

  def assignee_eligible
    return if assignee_id.blank?
    return unless new_record? || will_save_change_to_assignee_id?
    return unless company
    return if CompanyStaffAccess.active_staff_for_company?(user_id: assignee_id, company: company)

    errors.add(:assignee_id, "must be an active staff member with payroll operations access to this company")
  end
end
