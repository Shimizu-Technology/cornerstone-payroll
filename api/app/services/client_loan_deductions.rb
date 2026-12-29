# frozen_string_literal: true

# Who has a loan being taken out of their pay, for a client login of the
# company: the person, the amount and what's left. It never tells a client
# login more than the Installment Loans report (client view) or a finished
# payroll already shows, and never the loan's name (it can say what the loan
# was for), its notes, or anything staff-only.
#
# - Which loans: the report's own loans (balance-tracked ones). A loan with no
#   balance kept is not in that report, so it is left out here too.
# - Status and what's left: the report's snapshot over finished payrolls, not
#   the live loan. A payroll staff haven't finished doesn't count yet, so a
#   loan paid off only by a draft payroll still shows what the report shows.
# - Being taken out: payroll's own rule (LoanSchedules.eligible?, which
#   includes the payroll field's start and end dates) on the payday asked
#   about.
# - Amount: what that payday would take: the schedule's amount, never more
#   than what's left.
class ClientLoanDeductions
  def self.for(company, pay_date:)
    new(company, pay_date: pay_date).rows
  end

  def initialize(company, pay_date:)
    @company = company
    @pay_date = pay_date
  end

  # In the report's order: by last name, first name, then loan.
  def rows
    InstallmentLoanReportBuilder.new(@company, pay_period_scope: PayPeriod.client_finished).loans
      .reject { |snapshot| snapshot[:employee].status == "terminated" }
      .filter_map { |snapshot| row(snapshot) }
  end

  private

  def row(snapshot)
    left = snapshot[:balance_as_of].to_d
    return unless snapshot[:status_as_of] == "active" && left.positive?

    loan = as_reported(snapshot[:loan])
    return unless LoanSchedules.eligible?(loan, pay_date: @pay_date)

    amount = scheduled_amount(loan)
    {
      employee_id: loan.employee_id,
      employee_name: loan.employee.full_name,
      amount: money(amount && [ amount, left ].min),
      schedule: loan.deduction_schedule,
      left: money(left)
    }
  end

  # The loan as the client report shows it: the report counts a loan paid off
  # only by a payroll staff haven't finished as still active. This copy is
  # read-only and only answers the eligibility question.
  def as_reported(loan)
    loan.status = "active" if loan.paid_off?
    loan.readonly!
    loan
  end

  # What payroll asks for on that payday, as the worksheet works it out
  # (NamedPayrollLoanInput.scheduled_request); for a loan on the second
  # payday of each month, its scheduled amount. nil when it's a share of each
  # paycheck rather than a set amount.
  def scheduled_amount(loan)
    return loan.payment_amount&.to_d if LoanSchedules.applies?(loan)
    return nil if loan.payment_amount.nil? && share_of_pay?(loan)

    NamedPayrollLoanInput.scheduled_request(loan, @pay_date).to_d
  end

  def share_of_pay?(loan)
    legacy = loan.employee.employee_deductions.active.find_by(deduction_type_id: loan.deduction_type_id) if loan.deduction_type_id
    return legacy.is_percentage? if legacy

    field = loan.employee_payroll_fields.active.effective_on(@pay_date).includes(:payroll_field_definition).first
    field&.amount_type == "percentage"
  end

  def money(value)
    value.nil? ? nil : format("%.2f", value.to_d)
  end
end
