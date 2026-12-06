# frozen_string_literal: true

# Append-only link from an approved late-correction plan to the payroll that
# pays it, recorded when that payroll did not exist yet at plan approval. The
# latest link is the plan's effective paying payroll.
class PayrollLateCorrectionDelivery < ApplicationRecord
  belongs_to :company
  belongs_to :pay_period
  belongs_to :payroll_late_correction_disposition
  belongs_to :target_pay_period, class_name: "PayPeriod"
  belongs_to :linked_by, class_name: "User"

  validates :linked_at, presence: true
  validate :tenant_relations_match

  before_destroy { raise ActiveRecord::ReadOnlyRecord, "Late-correction deliveries are append-only" }

  def readonly?
    persisted?
  end

  private

  def tenant_relations_match
    disposition = payroll_late_correction_disposition
    if disposition && (disposition.company_id != company_id || disposition.pay_period_id != pay_period_id)
      errors.add(:payroll_late_correction_disposition, "must belong to the same pay period")
    end
    return unless target_pay_period

    errors.add(:target_pay_period, "must belong to the same company") if target_pay_period.company_id != company_id
    errors.add(:target_pay_period, "must be a different payroll") if target_pay_period_id == pay_period_id
  end
end
