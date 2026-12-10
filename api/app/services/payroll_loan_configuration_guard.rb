# frozen_string_literal: true

# A direct amount has no loan identity and is separate from named repayments.
# Before commit, make sure it has not silently replaced a due ledger payment on
# a paycheck saved under the older suppression behavior.
#
# A scheduled loan (docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §5.5 step 3) is
# checked against its line: at commit, the line commit step 1 checked
# (schedule_lines), satisfied by a row equal to taken or by taken = 0; at
# calculation, the calculator's line (schedule_line_for), due when its target
# is positive. Every-payday loans keep the check below.
class PayrollLoanConfigurationGuard
  def self.validate!(employee:, payroll_item:, schedule_lines: nil, schedule_line_for: nil)
    return unless payroll_item.loan_deduction.to_d.positive?

    pay_date = payroll_item.pay_period.pay_date
    all_loans = employee.employee_loans.includes(:deduction_type).to_a
    scheduled, every_payday = all_loans.partition { |loan| LoanSchedules.applies?(loan) }
    loans = every_payday.select do |loan|
      requested_amount = loan.payment_amount || loan.current_balance || 0
      loan.scheduled_payment_for(pay_date: pay_date, requested_amount: requested_amount).positive? &&
        loan.repayment_schedule_active_on?(pay_date)
    end
    available = payroll_item.payroll_item_deductions.select { |deduction| deduction.amount.to_d.positive? }
    missing_scheduled = scheduled.reject do |loan|
      scheduled_loan_satisfied?(loan, payroll_item, available, schedule_lines: schedule_lines, schedule_line_for: schedule_line_for)
    end
    if missing_scheduled.any?
      raise ArgumentError, "The named deduction for #{missing_scheduled.map(&:name).join(', ')} is missing. Unapprove and recalculate this payroll; the separate direct amount is not recorded in that ledger."
    end
    shared_type_ids = loans.group_by(&:deduction_type_id).select { |type_id, group| type_id.present? && group.size > 1 }.keys
    missing = loans.reject do |loan|
      # An explicit $0 (worksheet or the active linked field's manual amount)
      # skips the loan, as the calculator reads it.
      next true if LoanSchedules.explicit_request(payroll_item, loan)&.zero?

      match_index = available.index { |deduction| deduction.employee_loan_id == loan.id }
      if match_index.nil? && loan.deduction_type_id.present? && !shared_type_ids.include?(loan.deduction_type_id)
        match_index = available.index do |deduction|
          deduction.employee_loan_id.blank? && deduction.deduction_type_id == loan.deduction_type_id
        end
      end
      available.delete_at(match_index) if match_index
      # The net-pay floor cut this loan to $0, so it has no row (issue #1119).
      match_index.present? || payroll_item.floor_capped_loan_payments.key?(loan.id.to_s)
    end
    return if missing.empty?

    raise ArgumentError, "The named deduction for #{missing.map(&:name).join(', ')} is missing. Unapprove and recalculate this payroll; the separate direct amount is not recorded in that ledger."
  end

  def self.scheduled_loan_satisfied?(loan, payroll_item, available, schedule_lines:, schedule_line_for:)
    rows = available.select { |deduction| deduction.employee_loan_id == loan.id }
    if schedule_lines
      line = schedule_lines.to_h[loan.id]
      return true if line.nil? || line.taken.to_d.zero?

      return rows.sum(0.to_d) { |row| row.amount.to_d } == line.taken.to_d
    end

    # An explicit $0 (worksheet or the active linked field's manual amount)
    # skips the loan, as the calculator reads it.
    return true if LoanSchedules.explicit_request(payroll_item, loan)&.zero?

    line = if schedule_line_for
      schedule_line_for.call(loan)
    elsif LoanSchedules.eligible?(loan, pay_date: payroll_item.pay_period.pay_date, payroll_item: payroll_item)
      LoanSchedules::RunContext.new(payroll_item.pay_period).line_for(loan, payroll_item: payroll_item)
    end
    line.nil? || line.target.to_d.zero? || rows.any?
  end
  private_class_method :scheduled_loan_satisfied?
end
