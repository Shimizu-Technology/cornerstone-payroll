# frozen_string_literal: true

# Prevents a payroll correction from replacing or reversing liability journal
# entries while an active outgoing payment still points at those entries.
# Staff must void a paid or prepared payment first so
# both the liability and payment histories remain explicit and explainable.
class PayrollLiabilityPaymentGuard
  def self.ensure_clear!(pay_period:, error_class:, action:, retirement_preflight: nil)
    retiring_ids = []
    if retirement_preflight
      unless retirement_preflight.is_a?(PayrollRevisionPaymentPreflight) && retirement_preflight.pay_period.id == pay_period.id
        raise error_class, "Payment retirement preflight must belong to this payroll"
      end
      retiring_ids = retirement_preflight.retirement_payment_ids
    end
    payments = NonEmployeeCheck.active
      .joins(payroll_liability_check_allocations: { payroll_liability_entry: :payroll_liability_posting })
      .where(payroll_liability_postings: { pay_period_id: pay_period.id })
      .where.not(id: retiring_ids)
      .distinct
      .order(:id)
      .to_a
    unresolved = RemittanceSettlement.unresolved_for(pay_period)
    period_payment_ids = PayrollLiabilityCheckAllocation.joins(payroll_liability_entry: :payroll_liability_posting)
      .where(company_id: pay_period.company_id, payroll_liability_postings: { pay_period_id: pay_period.id })
      .select(:non_employee_check_id)
    unsettled = RemittanceSettlement.current.unapplied.where(company_id: pay_period.company_id)
    issued_proof = unsettled.where(issued_reservation_id: period_payment_ids)
    if unresolved.or(issued_proof).exists?
      raise error_class, "A recorded remittance for this period isn't applied. Apply it or mark it not for this period first."
    end
    return if payments.empty?

    references = payments.map do |payment|
      label = payment.payment_method == "check" ? "check #{payment.check_number}" : payment.payment_method.upcase
      "#{label} to #{payment.payable_to} (#{payment.check_status})"
    end.join(", ")

    raise error_class,
          "Void the linked liability payment before #{action}: #{references}"
  end
end
