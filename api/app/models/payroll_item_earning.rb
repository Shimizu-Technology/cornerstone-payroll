# frozen_string_literal: true

class PayrollItemEarning < ApplicationRecord
  include CompanyFromParent
  include TrainingBaselineImmutable
  # prevailing_wage_cash_fringe: cash paid in lieu of prevailing-wage fringe
  # benefits on certified lines (docs/certified-payroll/CALCULATION_DESIGN.md
  # §4.2). Taxable wages, so it stays out of PayrollEarningsRounding::NON_TAXABLE_CATEGORIES.
  CATEGORIES = %w[
    regular overtime holiday pto salary bonus tips service_charge reimbursement non_taxable contract_fee other
    prevailing_wage_cash_fringe
  ].freeze

  belongs_to :payroll_item
  inherit_company_from :payroll_item

  validates :category, presence: true, inclusion: { in: CATEGORIES }
  validates :label, presence: true
  validates :amount, presence: true, numericality: true
  validates :hours, numericality: true, allow_nil: true
  validates :hours, numericality: { greater_than_or_equal_to: 0 }, allow_nil: true, unless: -> { payroll_item&.signed_correction_components? }
  validates :label, uniqueness: { scope: [ :payroll_item_id, :category ] }

  # Rows whose hours are the units the amount was paid on, not hours worked,
  # so worked-hour breakdowns leave them out; the stub still shows them
  # (docs/certified-payroll/CALCULATION_DESIGN.md §4.1, §11.5): a cash fringe
  # row, and on a certified paycheck (the certified marker) an overtime row,
  # which carries only the half-time premium on hours its regular rows
  # already count. Ordinary paychecks never carry the marker.
  def self.units_only?(earning, payroll_item)
    earning.category == "prevailing_wage_cash_fringe" ||
      (earning.category == "overtime" && payroll_item.certified_calculated_at.present?)
  end
end
