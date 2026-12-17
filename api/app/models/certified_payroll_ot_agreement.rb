# frozen_string_literal: true

# A recorded advance agreement to pay one employee's overtime at the rate in
# effect (29 U.S.C. § 207(g)(2); docs/certified-payroll/SPEC.md §4.1 item 1,
# §5.2 step 2). A workweek uses the rate in effect only when an agreement
# covers the whole week; otherwise CP-1.3b uses the weighted average
# (29 CFR 778.115), and only when the week's work is of different kinds
# (CertifiedPayroll::OvertimeAllocation.rate_in_effect_allowed?). A line that
# used an agreement stores its id and facts, so a change after calculation
# makes the paycheck stale, and once an approved payroll used it only its note
# can change (CertifiedPayrollOtAgreementGuards).
class CertifiedPayrollOtAgreement < ApplicationRecord
  belongs_to :company
  belongs_to :employee
  belongs_to :recorded_by, class_name: "User", foreign_key: :recorded_by_user_id

  validates :agreed_on, :effective_on, :document_storage_key, presence: true
  validates :document_storage_key, length: { maximum: 500 }
  validate :dates_in_order
  validate :employee_in_company

  # Agreements that cover every day from week_start to week_start + 6.
  scope :covering_week, ->(company_id:, employee_id:, week_start:) {
    where(company_id: company_id, employee_id: employee_id).where(effective_on: ..week_start)
      .where("ends_on IS NULL OR ends_on >= ?", week_start + 6).order(:id)
  }

  # What a certified line relied on, compared at approval (CALCULATION_DESIGN.md §11.4).
  def facts
    { "agreed_on" => agreed_on.iso8601, "document_storage_key" => document_storage_key, "effective_on" => effective_on.iso8601,
      "ends_on" => ends_on&.iso8601 }
  end

  private

  def dates_in_order
    return unless agreed_on && effective_on

    # Same-day can't show the agreement came before the work (29 U.S.C. § 207(g)(2)).
    errors.add(:agreed_on, "must be made before the date the agreement takes effect") if agreed_on >= effective_on
    errors.add(:ends_on, "must be on or after the date the agreement takes effect") if ends_on && ends_on < effective_on
  end

  def employee_in_company
    errors.add(:employee, "must belong to this company") if employee && company_id && employee.company_id != company_id
  end
end
