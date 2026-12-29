# frozen_string_literal: true

# A restarted loan can be absent from paychecks calculated while it was
# closed or paused. Find those saved runs without recalculating them.
# Parallel comparisons are left out: they are never committed.
class LoanPayrollRecalculation
  def initialize(loan)
    @loan = loan
  end

  def affected_payrolls
    return [] unless loan.active?

    PayrollItem.financially_reportable.where(company_id: loan.company_id, employee_id: loan.employee_id)
      .joins(:pay_period).merge(PayPeriod.where(company_id: loan.company_id, status: %w[calculated approved], committed_at: nil, parallel_run: false))
      .includes(:pay_period, :payroll_item_deductions).order("pay_periods.start_date", "pay_periods.id")
      .filter_map do |item|
        next if item.correction_entry? || deduction_present?(item) || !deduction_due?(item)

        item.pay_period.slice(:id, :company_id, :start_date, :end_date, :status)
      end.uniq
  end

  private

  attr_reader :loan

  def deduction_present?(item)
    item.payroll_item_deductions.any? do |row|
      row.employee_loan_id == loan.id && !row.employer_contribution? && row.amount.positive?
    end
  end

  def deduction_due?(item)
    period = item.pay_period
    scheduled = LoanSchedules.applies?(loan)
    requested = LoanSchedules.explicit_request(item, loan)
    return false if requested && !requested.positive?

    named = item.named_loan_payments.to_h.key?(loan.id.to_s)
    contractor_field_required = item.contractor? && (scheduled || !named)
    return false unless LoanSchedules.eligible?(loan, pay_date: period.pay_date, payroll_item: item, contractor: contractor_field_required)

    if scheduled
      line = LoanSchedules::RunContext.new(period).line_for(loan, payroll_item: item)
      return line&.target&.positive? && (period.recurring_items_enabled? || line.collect_only? || requested.present?)
    end

    return false unless period.recurring_items_enabled? || requested.present?

    loan.scheduled_payment_for(pay_date: period.pay_date, requested_amount: requested || default_amount(item)).positive?
  rescue ArgumentError
    # A scheduled target that the worksheet also cannot calculate does not
    # establish that a deduction is due on this run.
    false
  end

  def default_amount(item)
    return loan.payment_amount if loan.payment_amount

    field = loan.employee_payroll_fields.active.effective_on(item.pay_period.pay_date)
      .joins(:payroll_field_definition).where(payroll_field_definitions: { active: true }).first
    return field.effective_amount_for(item.gross_pay) if field

    loan.employee.employee_deductions.active.find_by(deduction_type_id: loan.deduction_type_id)&.calculate_amount(item.gross_pay) || 0
  end
end
