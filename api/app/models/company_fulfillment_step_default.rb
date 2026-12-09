# frozen_string_literal: true

# One company's own setting for one of the four core fulfillment steps. A row
# replaces the organization and platform defaults for that step as a whole
# (CloseoutChecklists::FulfillmentStepDefaultsResolver). Changing a row only
# affects pay runs generated afterwards.
class CompanyFulfillmentStepDefault < ApplicationRecord
  belongs_to :company
  belongs_to :default_assignee, class_name: "User", optional: true
  belongs_to :updated_by, class_name: "User", optional: true

  validates :step_key, inclusion: { in: CloseoutChecklists::Catalog::CORE_STEP_KEYS }
  validates :step_key, uniqueness: { scope: :company_id }
  validates :enabled, :proof_required, inclusion: { in: [ true, false ] }
  validates :due_offset_days_from_payday,
    numericality: { only_integer: true, in: CloseoutChecklists::Catalog::DUE_OFFSET_RANGE }
  validate :default_assignee_eligible

  private

  def default_assignee_eligible
    return if default_assignee_id.blank?
    return unless new_record? || will_save_change_to_default_assignee_id?
    return unless company
    return if CompanyStaffAccess.active_staff_for_company?(user_id: default_assignee_id, company: company)

    errors.add(:default_assignee_id, "must be an active staff member with payroll operations access to this company")
  end
end
