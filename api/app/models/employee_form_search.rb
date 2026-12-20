# frozen_string_literal: true

# "Searched, not found" (onboarding spec v6 §3.2): someone looked for a
# worker's paper form and didn't find it. Append-only. The tracker moves an
# imported W-4 election to "Missing — no paper found"; withholding never
# changes because of it. Whether to move someone to default withholding is a
# staff decision, made case by case.
class EmployeeFormSearch < ApplicationRecord
  FORM_KINDS = %w[w4 w9].freeze
  MAX_REASON_LENGTH = 500
  # Reasons are free text; keep SSNs, EINs and document numbers out of them
  # (HrTaskEvidence's scan, plus the hyphenated EIN shape W-4 entries refuse).

  belongs_to :company
  belongs_to :employee
  belongs_to :recorded_by, class_name: "User"

  validates :form_kind, inclusion: { in: FORM_KINDS }
  validates :outcome, inclusion: { in: %w[not_found] }
  validates :reason, presence: true, length: { maximum: MAX_REASON_LENGTH }
  validates :recorded_at, presence: true
  validate :reason_has_no_identifiers
  validate :same_company

  def readonly?
    persisted? || super
  end

  private

  def reason_has_no_identifiers
    HrTaskEvidence.reject_identifiers!(reason)
    if W4EmployeeEntries::EIN_PATTERN.match?(HrTaskEvidence.normalize_for_scan(reason).to_s)
      errors.add(:reason, "can't include a Social Security number or other taxpayer ID")
    end
  rescue HrTaskWriter::Invalid
    errors.add(:reason, "can't include a Social Security number or other taxpayer ID")
  end

  def same_company
    errors.add(:employee, "must belong to the same company") if employee && employee.company_id != company_id
  end
end
