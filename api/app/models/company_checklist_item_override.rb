# frozen_string_literal: true

# A company's change to one firm checklist template (firm_override) or a
# checklist item only this company has (company_custom). Keyed by item_key.
# Company keys always start with company_ and firm keys never do, so a
# company item can't hide a firm template, including one added later.
class CompanyChecklistItemOverride < ApplicationRecord
  SOURCES = %w[firm_override company_custom].freeze

  belongs_to :company
  belongs_to :organization
  belongs_to :default_assignee, class_name: "User", optional: true
  belongs_to :updated_by, class_name: "User", optional: true

  validates :source, inclusion: { in: SOURCES }
  validates :item_key, format: { with: CloseoutChecklists::Catalog::ITEM_KEY_FORMAT }
  validates :item_key, uniqueness: { scope: :company_id }
  validates :label, :category, presence: true, if: -> { source == "company_custom" }
  validates :label, length: { maximum: CloseoutChecklists::Catalog::LABEL_MAX_LENGTH }, allow_nil: true
  validates :category, inclusion: { in: CloseoutChecklists::Catalog::CATEGORIES }, allow_nil: true
  validates :auto_check_signal, inclusion: { in: CloseoutChecklists::Catalog::AUTO_CHECK_SIGNALS }, allow_nil: true
  validates :due_offset_days_from_payday, numericality: { only_integer: true, in: CloseoutChecklists::Catalog::DUE_OFFSET_RANGE },
    allow_nil: true
  validates :position, numericality: { only_integer: true, greater_than_or_equal_to: 0, less_than_or_equal_to: 10_000 }
  validate :item_key_namespace
  validate :organization_matches_company
  validate :default_assignee_eligible

  private

  def item_key_namespace
    return if (source == "company_custom") == CloseoutChecklists::Catalog.company_item_key?(item_key)

    prefix = CloseoutChecklists::Catalog::COMPANY_ITEM_KEY_PREFIX
    errors.add(:item_key, source == "company_custom" ? "must start with #{prefix}" : "can't start with #{prefix}")
  end

  def organization_matches_company
    return unless company

    errors.add(:organization, "must match the company's organization") if organization_id != company.organization_id
  end

  def default_assignee_eligible
    return if default_assignee_id.blank?
    return unless new_record? || will_save_change_to_default_assignee_id?
    return unless company
    return if CompanyStaffAccess.active_staff_for_company?(user_id: default_assignee_id, company: company)

    errors.add(:default_assignee_id, "must be an active staff member with payroll operations access to this company")
  end
end
