# frozen_string_literal: true

# Who has a loan being taken out of their pay, for a client login of the
# company: the person, the amount each payday and what's left. Client logins
# already see pay amounts and the Installment Loans report, so this shows
# nothing new; it shows less than that report on purpose. Never the loan's
# name (it can say what the loan was for), its notes, or anything staff-only.
#
# "What's left" is the client-facing balance the Installment Loans report
# already works out: payrolls staff haven't finished don't count yet.
class ClientLoanDeductions
  def self.for(company)
    new(company).rows
  end

  def initialize(company)
    @company = company
    @today = PayrollBusinessClock.today
  end

  def rows
    balances = InstallmentLoanReportBuilder.new(@company, pay_period_scope: PayPeriod.client_finished).loans
      .to_h { |snapshot| [ snapshot[:loan].id, snapshot[:balance_as_of] ] }

    @company.employee_loans.active
      .joins(:employee).merge(Employee.where.not(status: "terminated"))
      .includes(:employee, :deduction_type, employee_payroll_fields: :payroll_field_definition)
      .order("employees.last_name ASC, employees.first_name ASC, employee_loans.id ASC")
      .filter_map { |loan| row(loan, balances) }
  end

  private

  def row(loan, balances)
    schedule = payday_schedule(loan)
    return unless schedule

    left = loan.balance_tracked? ? balances[loan.id] : nil
    return if left&.zero?

    {
      employee_id: loan.employee_id,
      employee_name: loan.employee.full_name,
      amount: money(LoanSchedules.applies?(loan) ? loan.payment_amount : schedule_amount(schedule)),
      schedule: loan.deduction_schedule,
      left: money(left)
    }
  end

  # The same schedule the staff loans screen counts as running: a linked
  # payroll field, or the older recurring deduction, that's on today.
  def payday_schedule(loan)
    field = loan.employee_payroll_fields.first
    if field
      return field if field.active? && field.payroll_field_definition.active? && (field.end_date.nil? || field.end_date >= @today)
      return nil
    end
    return nil unless loan.deduction_type&.active?

    loan.employee.employee_deductions.find_by(deduction_type_id: loan.deduction_type_id, active: true)
  end

  # What payroll takes each payday: the schedule's own amount. nil when it's a
  # share of each paycheck rather than a set amount.
  def schedule_amount(schedule)
    if schedule.is_a?(EmployeePayrollField)
      schedule.amount_type == "percentage" ? nil : schedule.effective_amount_for(0)
    else
      schedule.is_percentage? ? nil : schedule.amount
    end
  end

  def money(value)
    value.nil? ? nil : format("%.2f", value.to_d)
  end
end
