# frozen_string_literal: true

# Synthetic loan schedule rows for specs (docs/payroll/LOAN_DEDUCTION_SCHEDULES.md).
# Nothing in the app writes these yet, so specs insert them directly.
module LoanScheduleHelpers
  def schedule_activation!(company, actor)
    CompanyModuleSwitch.create!(company: company, key: LoanSchedules::SCHEDULE_KEY,
      turned_on_at: Time.current, turned_on_by: actor)
  end

  def scheduled_loan!(employee, actor: nil, **attributes)
    EmployeeLoan.create!({
      employee: employee, company: employee.company, name: "Truck loan", original_amount: 1_000,
      current_balance: 1_000, opening_balance: 1_000, balance_as_of: Date.new(2024, 1, 1), payment_amount: 100,
      first_deduction_date: Date.new(2024, 1, 1), status: "active", created_by: actor,
      deduction_schedule: LoanSchedules::SECOND_PAYDAY_OF_MONTH
    }.merge(attributes))
  end

  def schedule_line!(item:, loan:, activation:, **attributes)
    PayrollItemLoanScheduleLine.create!({
      payroll_item: item, pay_period: item.pay_period, employee_loan: loan, switch_activation: activation,
      slot_status: "scheduled", slot_basis: "schedule", slot_month: item.pay_period.pay_date.beginning_of_month,
      scheduled_amount: 100, carried_in: 0, target: 100, taken: 100
    }.merge(attributes))
  end

  def due_entry!(loan, pay_period:, amount: 100, pay_date: pay_period.pay_date)
    LoanSchedules::Ledger.append!(loan, entry_type: "due", amount: amount, due_month: pay_date.beginning_of_month,
      slot_pay_date: pay_date, pay_period: pay_period)
  end
end

RSpec.configure { |config| config.include LoanScheduleHelpers }
