# frozen_string_literal: true

class DeductionType < ApplicationRecord
  CATEGORIES = %w[pre_tax post_tax employer_contribution].freeze
  SUB_CATEGORIES = %w[
    retirement insurance garnishment loan rent phone benefit
    allotment reimbursement child_support other
  ].freeze
  REPORTING_GROUPS = PayrollReportingGroups::GROUPS
  # Copeland Act class (29 CFR Part 3; docs/certified-payroll/SPEC.md §5.3).
  # Read only on paychecks with covered certified hours
  # (CertifiedPayroll::CopelandCheck); every type starts unclassified, which
  # blocks there (fail closed).
  COPELAND_CATEGORIES = %w[statutory permitted_3_5 dol_approved_3_6 restricted unclassified].freeze
  # Classes that pass only with a current DOL approval (29 CFR 3.6).
  COPELAND_APPROVAL_CATEGORIES = %w[dol_approved_3_6 restricted].freeze

  belongs_to :company
  has_many :employee_deductions, dependent: :destroy
  has_many :employees, through: :employee_deductions
  has_many :payroll_item_deductions, dependent: :restrict_with_error
  has_many :employee_loans, dependent: :nullify

  validate :supported_pretax_configuration, unless: -> { validation_context == :payroll_field_posting }

  validates :name, presence: true
  validates :name, uniqueness: { scope: :company_id }
  validates :category, inclusion: { in: CATEGORIES }
  validates :sub_category, inclusion: { in: SUB_CATEGORIES }, allow_nil: true
  validates :reporting_group, inclusion: { in: REPORTING_GROUPS }, allow_nil: true
  validates :copeland_category, inclusion: { in: COPELAND_CATEGORIES }
  validates :dol_approval_reference, length: { maximum: 200 }
  validate :copeland_classification_consistent

  before_validation :normalize_reporting_group
  before_validation :normalize_copeland_fields

  scope :active, -> { where(active: true) }
  scope :pre_tax, -> { where(category: "pre_tax") }
  scope :post_tax, -> { where(category: "post_tax") }
  scope :employer_contribution, -> { where(category: "employer_contribution") }
  scope :check_generating, -> { where(generates_check: true) }
  scope :by_sub_category, ->(sub) { where(sub_category: sub) }

  def pre_tax?
    category == "pre_tax"
  end

  def post_tax?
    category == "post_tax"
  end

  def employer_contribution?
    category == "employer_contribution"
  end

  def loan?
    sub_category == "loan"
  end

  def garnishment?
    sub_category.in?(%w[garnishment child_support])
  end

  def section_125?
    Section125Configuration.covered?(name: name, category: sub_category, pre_tax: category == "pre_tax")
  end

  # A DOL approval reference on file that hasn't expired by the date (29 CFR 3.6).
  def dol_approval_current_on?(date)
    dol_approval_reference.present? && (dol_approval_expires_on.nil? || dol_approval_expires_on >= date)
  end

  private

  def normalize_copeland_fields
    self.dol_approval_reference = dol_approval_reference.to_s.strip.presence
  end

  # A loan or advance repayment is never statutory, so the no-profit check
  # (29 CFR 3.5(b)) can't be skipped by classing it that way.
  def copeland_classification_consistent
    if copeland_category == "statutory" && loan?
      errors.add(:copeland_category, "can't be statutory for a loan or advance repayment")
    end
    if copeland_category == "dol_approved_3_6" && dol_approval_reference.blank?
      errors.add(:dol_approval_reference, "is required for a DOL-approved deduction (29 CFR 3.6)")
    end
    errors.add(:dol_approval_expires_on, "needs a DOL approval reference") if dol_approval_expires_on.present? && dol_approval_reference.blank?
    # An unparseable date (2026-02-30) casts to nil, which would silently turn
    # an approval with an end date into one with none, and a JSON scalar (123,
    # true) must not reach the database. A blank value clears it.
    raw = dol_approval_expires_on_before_type_cast
    if !dol_approval_expires_on.is_a?(Date) && raw.to_s.strip.present?
      errors.add(:dol_approval_expires_on, "isn't a valid date (use YYYY-MM-DD)")
    end
  end

  def supported_pretax_configuration
    return unless section_125?

    previously_covered = Section125Configuration.covered?(
      name: name_in_database, category: sub_category_in_database, pre_tax: category_in_database == "pre_tax"
    )
    return unless new_record? || !previously_covered || (active? && will_save_change_to_active?)

    errors.add(:base, Section125Configuration::MESSAGE)
  end

  def normalize_reporting_group
    self.reporting_group = PayrollReportingGroups.normalize(reporting_group)
  end
end
