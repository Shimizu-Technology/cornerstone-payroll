# frozen_string_literal: true

class PayrollItemFieldEntry < ApplicationRecord
  include CompanyFromParent
  include TrainingBaselineImmutable
  SOURCES = %w[employee_default manual import system].freeze
  REPORTING_GROUPS = PayrollReportingGroups::GROUPS

  belongs_to :payroll_item
  inherit_company_from :payroll_item
  belongs_to :payroll_field_definition, optional: true

  validates :label, presence: true
  validates :kind, inclusion: { in: PayrollFieldDefinition::KINDS }
  validates :tax_treatment, inclusion: { in: PayrollFieldDefinition::TAX_TREATMENTS }
  validates :category, inclusion: { in: PayrollFieldDefinition::CATEGORIES }
  validates :source, inclusion: { in: SOURCES }
  validates :amount, numericality: true
  validates :amount, numericality: { greater_than_or_equal_to: 0 }, unless: -> { payroll_item&.signed_correction_components? }
  validates :reporting_group, inclusion: { in: REPORTING_GROUPS }, allow_nil: true
  validates :payroll_field_definition_id, uniqueness: { scope: :payroll_item_id }, allow_nil: true
  validate :kind_matches_tax_treatment
  validate :supported_pretax_configuration

  # Set only on the in-memory copy a corrective paycheck recalculates, when
  # staff changed this line's amount; the saved field assignment must not
  # reset it (IssueCorrectivePaycheckService#clone_original_payroll_field_entries!).
  attr_accessor :correction_amount_locked

  scope :active, -> { where(active: true) }
  scope :employee_paid, -> { where(employee_paid: true) }
  scope :employer_paid, -> { where(employer_paid: true) }
  scope :by_treatment, ->(treatment) { where(tax_treatment: treatment) }

  def taxable_addition?
    tax_treatment == "taxable_addition"
  end

  def non_taxable_addition?
    tax_treatment == "non_taxable_addition"
  end

  def pre_tax_deduction?
    tax_treatment == "pre_tax_deduction"
  end

  def post_tax_deduction?
    tax_treatment == "post_tax_deduction"
  end

  def employer_contribution?
    tax_treatment == "employer_contribution"
  end

  def restricted_pre_tax_deduction?
    Section125Configuration.covered?(name: label, category: category, pre_tax: pre_tax_deduction?)
  end

  def legacy_pre_tax_definition?
    return false if payroll_field_definition_id.blank?

    definition = PayrollFieldDefinition.find_by(
      id: payroll_field_definition_id, company_id: payroll_item&.company_id,
      active: true, kind: "deduction", category: category, tax_treatment: "pre_tax_deduction"
    )
    definition&.section_125?
  end

  before_validation :normalize_reporting_group

  private

  def supported_pretax_configuration
    return unless restricted_pre_tax_deduction?
    return unless new_record? || (active? && will_save_change_to_active?) ||
      %w[payroll_item_id payroll_field_definition_id label kind category tax_treatment].any? { |field| will_save_change_to_attribute?(field) }
    return if legacy_pre_tax_definition?

    errors.add(:base, Section125Configuration::MESSAGE)
  end

  def normalize_reporting_group
    self.reporting_group = PayrollReportingGroups.normalize(reporting_group)
  end

  def kind_matches_tax_treatment
    valid = case kind
    when "addition"
      tax_treatment.in?(%w[taxable_addition non_taxable_addition])
    when "deduction"
      tax_treatment.in?(%w[pre_tax_deduction post_tax_deduction])
    when "employer_contribution"
      tax_treatment == "employer_contribution"
    else
      false
    end

    errors.add(:tax_treatment, "does not match field type") unless valid
  end
end
