# frozen_string_literal: true

class PayrollFieldDefinition < ApplicationRecord
  KINDS = %w[addition deduction employer_contribution].freeze
  TAX_TREATMENTS = %w[
    taxable_addition
    non_taxable_addition
    pre_tax_deduction
    post_tax_deduction
    employer_contribution
  ].freeze
  CATEGORIES = %w[
    loan retirement insurance rent allotment reimbursement
    garnishment child_support phone benefit other
  ].freeze
  AMOUNT_TYPES = %w[manual fixed percentage].freeze
  REPORTING_GROUPS = PayrollReportingGroups::GROUPS

  belongs_to :company
  belongs_to :owner_employee, class_name: "Employee", optional: true
  has_many :employee_payroll_fields, dependent: :destroy
  has_many :employees, through: :employee_payroll_fields
  has_many :payroll_item_field_entries, dependent: :nullify

  validate :supported_pretax_configuration

  validates :name, presence: true, uniqueness: { scope: [ :company_id, :owner_employee_id ] }
  validates :kind, inclusion: { in: KINDS }
  validates :tax_treatment, inclusion: { in: TAX_TREATMENTS }
  validates :category, inclusion: { in: CATEGORIES }
  validates :amount_type, inclusion: { in: AMOUNT_TYPES }
  validates :reporting_group, inclusion: { in: REPORTING_GROUPS }, allow_nil: true
  validates :default_amount, numericality: { greater_than_or_equal_to: 0 }, allow_nil: true
  validates :default_percentage, numericality: { greater_than_or_equal_to: 0 }, allow_nil: true
  validate :kind_matches_tax_treatment
  validate :owner_belongs_to_company
  validate :linked_loan_treatment_is_preserved
  validate :scope_is_immutable

  scope :active, -> { where(active: true) }
  scope :client_wide, -> { where(owner_employee_id: nil) }
  scope :visible_in_payroll_grid, -> { where(show_in_payroll_grid: true) }
  scope :ordered, -> { order(:sort_order, :name) }

  before_validation :normalize_blank_amounts

  def addition?
    kind == "addition"
  end

  def deduction?
    kind == "deduction"
  end

  def employer_contribution?
    kind == "employer_contribution"
  end

  def employee_paid?
    deduction?
  end

  def employer_paid?
    employer_contribution?
  end

  def employee_only?
    owner_employee_id.present?
  end

  def section_125?
    Section125Configuration.covered?(name: name, category: category, pre_tax: tax_treatment == "pre_tax_deduction")
  end

  private

  def supported_pretax_configuration
    return unless section_125?
    return if new_record? && !active? && validation_context == Section125Configuration::INACTIVE_IMPORT_CONTEXT

    previously_covered = Section125Configuration.covered?(
      name: name_in_database, category: category_in_database, pre_tax: tax_treatment_in_database == "pre_tax_deduction"
    )
    return unless new_record? || !previously_covered || (active? && will_save_change_to_active?)

    errors.add(:base, Section125Configuration::MESSAGE)
  end

  def normalize_blank_amounts
    self.category = "other" if category.blank?
    self.amount_type = "fixed" if amount_type.blank?
    self.default_amount = nil if default_amount.to_s.blank?
    self.default_percentage = nil if default_percentage.to_s.blank?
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

  def scope_is_immutable
    return unless persisted?
    return unless will_save_change_to_company_id? || will_save_change_to_owner_employee_id?

    errors.add(:base, "A payroll field's client and employee scope cannot be changed")
  end

  def linked_loan_treatment_is_preserved
    return unless persisted? && employee_payroll_fields.where.not(employee_loan_id: nil).exists?
    return if kind == "deduction" && tax_treatment == "post_tax_deduction" && category == "loan" && amount_type == "fixed"

    errors.add(:base, "A linked loan must remain a fixed post-tax loan deduction")
  end

  def owner_belongs_to_company
    return if owner_employee.blank? || owner_employee.company_id == company_id

    errors.add(:owner_employee, "must belong to the same client")
  end
end
