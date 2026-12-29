# frozen_string_literal: true

# Who has a loan taken out of their pay, for a client login of the company
# that can send payroll changes: the person, the installment, how often it's
# taken and what's left. The installment and how often go beyond what the
# Installment Loans report (client view) shows, which is why view-only logins
# are refused. Never the loan's name, its notes, or anything staff-only.
#
# - Which loans: the report's own loans (balance-tracked ones), for people
#   who haven't left. A loan with no balance kept is not in that report.
# - What's left and whether it's running: the report's snapshot over
#   finished payrolls, not the live loan. A paused, stopped or paid-off loan
#   is left out, and so is one that hasn't started yet (first deduction or
#   opening balance dated after today, as EmployeeLoan takes nothing before
#   balance_as_of) or whose deduction has ended today.
# - Installment and how often: the loan's own amount and schedule. No payday
#   is worked out here.
class ClientLoanDeductions
  def self.for(company)
    new(company).rows
  end

  def initialize(company)
    @company = company
    @today = PayrollBusinessClock.today
  end

  # In the report's order: by last name, first name, then loan.
  def rows
    InstallmentLoanReportBuilder.new(@company, pay_period_scope: PayPeriod.client_finished).loans
      .reject { |snapshot| snapshot[:employee].status == "terminated" }
      .filter_map { |snapshot| row(snapshot) }
  end

  private

  def row(snapshot)
    loan = snapshot[:loan]
    left = snapshot[:balance_as_of].to_d
    return unless snapshot[:status_as_of] == "active" && left.positive?
    return if loan.first_deduction_date.present? && loan.first_deduction_date > @today
    return if loan.balance_as_of.present? && loan.balance_as_of > @today
    return unless loan.repayment_schedule_active_on?(@today)

    {
      employee_id: loan.employee_id,
      employee_name: loan.employee.full_name,
      amount: loan.payment_amount && format("%.2f", loan.payment_amount.to_d),
      schedule: loan.deduction_schedule,
      left: format("%.2f", left)
    }
  end
end
