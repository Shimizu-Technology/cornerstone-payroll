# frozen_string_literal: true

# How one certified payroll project's weekly reports translate into a
# contractor portal's upload file (docs/certified-payroll/BUILD_PLAN.md
# CP-2.2, SPEC.md §4.4 item 14). One per project and portal type. Written
# only through CertifiedPayroll::PortalMappings, with the
# payroll.certified_payroll.portal_exports switch open.
#
# classification_mappings: { "<classification id>" => { "portal_craft" => "...", "portal_classification" => "..." } }
# deduction_mappings: { "<report Other deduction label>" => "<portal deduction code>" }
#
# include_pii adds the worker's full SSN, address, phone and email to the
# export. Off by default (SPECIALIST_REVIEW_LIST.md SR-14); turning it on
# records who did it and when.
class CertifiedPayrollPortalMapping < ApplicationRecord
  PORTAL_TYPES = %w[lcptracker emars custom_csv].freeze
  DEFAULT_MAX_ROWS_PER_FILE = 200
  MAX_ROWS_PER_FILE_LIMIT = 10_000
  CODE_MAX_LENGTH = 100

  belongs_to :company
  belongs_to :project, class_name: "CertifiedPayrollProject"
  belongs_to :pii_opted_in_by, class_name: "User", foreign_key: :pii_opted_in_by_user_id, optional: true
  belongs_to :created_by, class_name: "User", foreign_key: :created_by_user_id
  belongs_to :updated_by, class_name: "User", foreign_key: :updated_by_user_id

  validates :portal_type, inclusion: { in: PORTAL_TYPES }
  validates :max_rows_per_file, numericality: { only_integer: true, greater_than_or_equal_to: 1, less_than_or_equal_to: MAX_ROWS_PER_FILE_LIMIT }
  validates :portal_project_code, :portal_contractor_id, length: { maximum: CODE_MAX_LENGTH }
  validate :project_in_company
  validate :mappings_shape

  def classification_mapping(classification_id)
    entry = classification_mappings[classification_id.to_s]
    entry.is_a?(Hash) ? entry : nil
  end

  def deduction_code(label)
    code = deduction_mappings[label.to_s.strip]
    code.is_a?(String) && code.strip.present? ? code.strip : nil
  end

  private

  def project_in_company
    errors.add(:project, "must belong to this company") if project && company_id && project.company_id != company_id
  end

  def mappings_shape
    unless classification_mappings.is_a?(Hash) && classification_mappings.all? { |key, value| key.to_s.match?(/\A\d+\z/) && value.is_a?(Hash) }
      errors.add(:classification_mappings, "must map classification ids to a portal craft and classification")
      return
    end
    classification_mappings.each_value do |value|
      unless (value.keys - %w[portal_craft portal_classification]).empty? &&
          value.values.all? { |text| text.nil? || (text.is_a?(String) && text.length <= CODE_MAX_LENGTH) }
        errors.add(:classification_mappings, "can hold a portal craft and classification of up to #{CODE_MAX_LENGTH} characters each")
        break
      end
    end
    unless deduction_mappings.is_a?(Hash) &&
        deduction_mappings.all? { |key, value| key.is_a?(String) && key.length <= 255 && value.is_a?(String) && value.length <= CODE_MAX_LENGTH }
      errors.add(:deduction_mappings, "must map each deduction to a portal code of up to #{CODE_MAX_LENGTH} characters")
    end
  end
end
