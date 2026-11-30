# frozen_string_literal: true

# Reporting-only reviewed W-2GU Box 12 TP (cash tips) and TT (qualified
# overtime compensation) classification for a committed native payroll item,
# an imported historical paycheck, or a non-overlapping historical YTD balance.
#
# Never mutates committed payroll items or historical paychecks. Preserves
# NULL (unreviewed) versus 0.00 (reviewed zero).
class YearEndBox12Classification < ApplicationRecord
  SOURCE_SCOPES = %w[payroll_item historical_paycheck historical_balance].freeze

  CLASSIFICATION_METHODS = {
    "pos_tender_reconciliation" => {
      label: "POS tender & tip-out reconciliation",
      description: "Voluntary cash, charged, and net tip-pool receipts verified from POS tender/tip-out exports (mandatory service charges excluded)."
    },
    "flsa_workweek_recalculation" => {
      label: "FLSA workweek recalculation",
      description: "FLSA-required 0.5x half-time premium verified from actual weekly hours worked (>40) and FLSA regular rate."
    },
    "source_payroll_review" => {
      label: "Source payroll register review",
      description: "Verified against original paycheck detail, time records, or prior-provider payroll registers."
    },
    "verified_nonqualifying_zero" => {
      label: "Verified nonqualifying (reviewed $0.00)",
      description: "Confirmed $0.00 qualifying TP or TT where Box 7 tips are $0 (e.g., non-cash tips excluded from Box 7, exempt employee, or non-FLSA contractual/daily overtime). Do not use for mandatory service charges still booked in Box 7."
    },
    "service_charge_wage_reclassification" => {
      label: "Mandatory service charges booked as tips (correction needed)",
      description: "Amounts booked as tips are actually mandatory service charges (regular wages). Blocks W-2 close-out until Box 3/Box 7 and affected 941s are corrected through the payroll correction or historical adjustment process."
    },
    "employer_attestation" => {
      label: "Employer attestation & worksheet",
      description: "Supported by signed employer worksheet or written determination retained in filing records."
    }
  }.freeze

  belongs_to :company
  belongs_to :employee
  belongs_to :payroll_item, optional: true
  belongs_to :historical_paycheck, optional: true
  belongs_to :historical_employee_ytd_balance, optional: true
  belongs_to :reviewed_by, class_name: "User", optional: true

  before_validation :populate_source_evidence_digest

  validates :tax_year,
    presence: true,
    numericality: { only_integer: true, greater_than_or_equal_to: 2026, less_than_or_equal_to: 2200 }
  validates :source_scope, inclusion: { in: SOURCE_SCOPES }
  validates :classification_method, inclusion: { in: CLASSIFICATION_METHODS.keys }
  validates :evidence_reference, presence: true
  validates :source_evidence_digest, presence: true, format: { with: /\A[0-9a-f]{64}\z/ }
  validates :reviewed_by_name, :reviewed_by_email, :reviewed_by_role, :reviewed_at, presence: true
  validates :cash_tips_reported, numericality: true, allow_nil: true
  validates :qualified_overtime_compensation, numericality: true, allow_nil: true

  validates :payroll_item_id, uniqueness: { scope: %i[company_id tax_year] }, if: -> { payroll_item_id.present? }
  validates :historical_paycheck_id, uniqueness: { scope: %i[company_id tax_year] }, if: -> { historical_paycheck_id.present? }
  validates :historical_employee_ytd_balance_id, uniqueness: { scope: %i[company_id tax_year] }, if: -> { historical_employee_ytd_balance_id.present? }

  validate :evidence_reference_trimmed_length
  validate :at_least_one_amount_present
  validate :source_reference_matches_scope
  validate :source_belongs_to_tenant_employee_and_year
  validate :historical_sources_do_not_overlap

  scope :for_company_year, ->(company_id, year) { where(company_id: company_id, tax_year: year) }

  def source_record
    case source_scope
    when "payroll_item" then payroll_item
    when "historical_paycheck" then historical_paycheck
    when "historical_balance" then historical_employee_ytd_balance
    end
  end

  def source_id
    case source_scope
    when "payroll_item" then payroll_item_id
    when "historical_paycheck" then historical_paycheck_id
    when "historical_balance" then historical_employee_ytd_balance_id
    end
  end

  def service_charge_misclassification?
    classification_method == "service_charge_wage_reclassification"
  end

  def source_evidence_current_for_payroll_item?(item, supplementals: nil)
    source_scope == "payroll_item" &&
      payroll_item_id == item.id &&
      source_evidence_digest == YearEnd::Box12SourceEvidence.for_payroll_item(item, supplementals: supplementals)
  end

  def source_evidence_current_for_historical_paycheck?(check, balance: nil)
    source_scope == "historical_paycheck" &&
      historical_paycheck_id == check.id &&
      source_evidence_digest == YearEnd::Box12SourceEvidence.for_historical_paycheck(check, balance: balance)
  end

  def source_evidence_current_for_historical_balance?(balance)
    source_scope == "historical_balance" &&
      historical_employee_ytd_balance_id == balance.id &&
      source_evidence_digest == YearEnd::Box12SourceEvidence.for_historical_balance(balance)
  end

  def current_source_evidence?
    record = source_record
    return false unless record

    source_evidence_digest == YearEnd::Box12SourceEvidence.for_source(source_scope, record)
  end

  def stale?
    !current_source_evidence?
  end

  def payload(stale: self.stale?)
    {
      id: id,
      company_id: company_id,
      employee_id: employee_id,
      tax_year: tax_year,
      source_scope: source_scope,
      payroll_item_id: payroll_item_id,
      historical_paycheck_id: historical_paycheck_id,
      historical_employee_ytd_balance_id: historical_employee_ytd_balance_id,
      cash_tips_reported: cash_tips_reported&.round(2)&.to_f,
      qualified_overtime_compensation: qualified_overtime_compensation&.round(2)&.to_f,
      classification_method: classification_method,
      classification_method_label: CLASSIFICATION_METHODS.dig(classification_method, :label),
      evidence_reference: evidence_reference,
      source_evidence_digest: source_evidence_digest,
      stale: stale,
      reviewed_by: {
        id: reviewed_by_id,
        name: reviewed_by_name,
        role: reviewed_by_role
      },
      reviewed_at: reviewed_at&.iso8601
    }
  end

  private

  def populate_source_evidence_digest
    return if source_evidence_digest.present?

    record = source_record
    return unless record && SOURCE_SCOPES.include?(source_scope)

    self.source_evidence_digest = YearEnd::Box12SourceEvidence.for_source(source_scope, record)
  end

  def evidence_reference_trimmed_length
    trimmed = evidence_reference.to_s.strip
    return if trimmed.length.between?(5, 2000)

    errors.add(:evidence_reference, "must be between 5 and 2000 characters")
  end

  def at_least_one_amount_present
    return if !cash_tips_reported.nil? || !qualified_overtime_compensation.nil?

    errors.add(:base, "Enter a reviewed cash tips (TP) amount, a reviewed qualified overtime (TT) amount, or both (use 0.00 for reviewed zero)")
  end

  def source_reference_matches_scope
    case source_scope
    when "payroll_item"
      errors.add(:payroll_item_id, "is required for payroll_item scope") if payroll_item_id.blank?
      errors.add(:base, "payroll_item scope cannot reference historical records") if historical_paycheck_id.present? || historical_employee_ytd_balance_id.present?
    when "historical_paycheck"
      errors.add(:historical_paycheck_id, "is required for historical_paycheck scope") if historical_paycheck_id.blank?
      errors.add(:base, "historical_paycheck scope cannot reference other sources") if payroll_item_id.present? || historical_employee_ytd_balance_id.present?
    when "historical_balance"
      errors.add(:historical_employee_ytd_balance_id, "is required for historical_balance scope") if historical_employee_ytd_balance_id.blank?
      errors.add(:base, "historical_balance scope cannot reference other sources") if payroll_item_id.present? || historical_paycheck_id.present?
    end
  end

  def source_belongs_to_tenant_employee_and_year
    errors.add(:employee, "must belong to the same company") if employee && employee.company_id != company_id

    case source_scope
    when "payroll_item"
      return unless payroll_item

      errors.add(:payroll_item, "must belong to the same company") if payroll_item.company_id != company_id
      errors.add(:payroll_item, "must belong to the same employee") if payroll_item.employee_id != employee_id
      if payroll_item.pay_period&.pay_date && payroll_item.pay_period.pay_date.year != tax_year
        errors.add(:tax_year, "must match the payroll item pay date year")
      end
    when "historical_paycheck"
      return unless historical_paycheck

      errors.add(:historical_paycheck, "must belong to the same company") if historical_paycheck.company_id != company_id
      errors.add(:historical_paycheck, "must belong to the same employee") if historical_paycheck.employee_id != employee_id
      if historical_paycheck.pay_date && historical_paycheck.pay_date.year != tax_year
        errors.add(:tax_year, "must match the historical paycheck pay date year")
      end
    when "historical_balance"
      return unless historical_employee_ytd_balance

      errors.add(:historical_employee_ytd_balance, "must belong to the same company") if historical_employee_ytd_balance.company_id != company_id
      errors.add(:historical_employee_ytd_balance, "must belong to the same employee") if historical_employee_ytd_balance.employee_id != employee_id
      if historical_employee_ytd_balance.tax_year != tax_year
        errors.add(:tax_year, "must match the historical balance tax year")
      end
    end
  end

  def historical_sources_do_not_overlap
    return unless company_id && employee_id && tax_year

    case source_scope
    when "historical_paycheck"
      return unless historical_paycheck

      batch_id = historical_paycheck.historical_import_batch_id
      overlap = self.class.for_company_year(company_id, tax_year)
        .where(employee_id: employee_id, source_scope: "historical_balance")
        .where.not(id: id)
        .joins(historical_employee_ytd_balance: :historical_ytd_bridge)
        .where(historical_ytd_bridges: { historical_import_batch_id: batch_id })
        .exists?
      errors.add(:base, "Cannot mix historical paycheck and historical balance classifications for the same import batch") if overlap
    when "historical_balance"
      return unless historical_employee_ytd_balance&.historical_ytd_bridge

      batch_id = historical_employee_ytd_balance.historical_ytd_bridge.historical_import_batch_id
      overlap = self.class.for_company_year(company_id, tax_year)
        .where(employee_id: employee_id, source_scope: "historical_paycheck")
        .where.not(id: id)
        .joins(:historical_paycheck)
        .where(historical_paychecks: { historical_import_batch_id: batch_id })
        .exists?
      errors.add(:base, "Cannot mix historical balance and historical paycheck classifications for the same import batch") if overlap
    end
  end
end
