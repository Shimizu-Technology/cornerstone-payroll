# frozen_string_literal: true

# An approved, timely decision to pay a time change found after approval or
# commit through exactly one later path, instead of recalculating this run.
# Each disposition covers the change from its base digest to the observed
# digest, so a chain of dispositions never assigns one change twice.
class PayrollLateCorrectionDisposition < ApplicationRecord
  PAYING_PATHS = %w[next_regular_payroll corrective_paycheck].freeze
  PAYING_PATH_LABELS = {
    "next_regular_payroll" => "Next regular payroll",
    "corrective_paycheck" => "Corrective paycheck"
  }.freeze

  belongs_to :company
  belongs_to :pay_period
  belongs_to :payroll_source_seal
  belongs_to :target_pay_period, class_name: "PayPeriod", optional: true
  belongs_to :approved_by, class_name: "User"

  validates :paying_path, inclusion: { in: PAYING_PATHS }
  validates :base_source_digest, :observed_source_digest, format: { with: PayrollSourceSeal::DIGEST_PATTERN }
  validates :deliver_by, :approved_at, presence: true
  validate :reason_length
  validate :digests_differ
  validate :tenant_relations_match

  before_destroy { raise ActiveRecord::ReadOnlyRecord, "Late-correction dispositions are append-only" }

  def readonly?
    persisted?
  end

  def delivered?
    target_pay_period&.committed? == true
  end

  private

  def reason_length
    return if reason.to_s.strip.length.between?(10, 1000)

    errors.add(:reason, "must be 10 to 1,000 characters")
  end

  def digests_differ
    errors.add(:observed_source_digest, "must differ from the base evidence") if base_source_digest == observed_source_digest
  end

  def tenant_relations_match
    errors.add(:pay_period, "must belong to the same company") if pay_period && pay_period.company_id != company_id
    if payroll_source_seal && (payroll_source_seal.company_id != company_id || payroll_source_seal.pay_period_id != pay_period_id)
      errors.add(:payroll_source_seal, "must belong to the same pay period")
    end
    return unless target_pay_period

    errors.add(:target_pay_period, "must belong to the same company") if target_pay_period.company_id != company_id
    errors.add(:target_pay_period, "must be a different payroll") if target_pay_period_id == pay_period_id
  end
end
