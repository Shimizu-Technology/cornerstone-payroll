# frozen_string_literal: true

# Append-only evidence that Payroll time was applied to a payable run: the
# reviewed manifest, the exact native day revisions written to each payroll
# item, and the dated authorization that allowed it (p2.11).
class NativeTimePayApplication < ApplicationRecord
  DIGEST_PATTERN = /\A[0-9a-f]{64}\z/

  belongs_to :company
  belongs_to :pay_period
  belongs_to :native_time_pay_authorization
  belongs_to :applied_by, class_name: "User"

  validates :idempotency_key, length: { minimum: 8, maximum: 128 }
  validates :request_fingerprint, :manifest_digest, :source_digest, :payable_revision_digest,
    format: { with: DIGEST_PATTERN }
  validates :employee_count, :day_count, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  validates :applied_at, presence: true
  validate :tenant_relations_match

  before_destroy { raise ActiveRecord::ReadOnlyRecord, "Payroll time applications are append-only" }

  def readonly?
    persisted?
  end

  def lines
    Array(evidence["lines"])
  end

  private

  def tenant_relations_match
    errors.add(:pay_period, "must belong to the same company") if pay_period && pay_period.company_id != company_id
    if native_time_pay_authorization && native_time_pay_authorization.company_id != company_id
      errors.add(:native_time_pay_authorization, "must belong to the same company")
    end
  end
end
