# frozen_string_literal: true

# Real payroll runs for scheduled loan specs (docs/payroll/LOAN_DEDUCTION_SCHEDULES.md
# §9, §12): calculate through PayrollItem#calculate!, then approve and commit
# through PayPeriodLifecycleService. Synthetic companies and employees only.
module LoanSchedulePayrollHelpers
  def loan_schedule_company!(frequency: :semimonthly, rule: "no_shift", calendar: "fed_and_guam")
    company = create(:company, name: "Sample Loan Co")
    actor = create(:user, company: company, role: "admin", name: "Sample Admin")
    attributes = ClientOperatingProfiles::LegacyProfileBuilder.attributes_for(company, effective_on: Date.new(2020, 1, 1))
    attributes[:options] = attributes.fetch(:options).merge("payday" => { "non_business_day_rule" => rule, "calendar" => calendar })
    ClientOperatingProfile.create!(attributes)
    if frequency == :biweekly
      # Saturday–Friday periods paid on the Friday they end.
      create(:company_pay_schedule, company: company, confirmed_by: actor, effective_on: Date.new(2026, 1, 1), frequency: "biweekly",
        period_rule: "biweekly", period_start_weekday: 6, period_anchor_date: Date.new(2026, 4, 18), pay_date_offset_days: 0)
    else
      # 1st–15th and 16th–month end, paid on the period end.
      create(:company_pay_schedule, company: company, confirmed_by: actor, effective_on: Date.new(2026, 1, 1),
        frequency: "semimonthly", period_rule: "semimonthly", pay_date_rule: "days_after_period_end", pay_date_offset_days: 0)
    end
    [ company, actor ]
  end

  def turn_on_loan_schedules!(company, actor)
    ModuleSwitch.turn_on!(company, LoanSchedules::SCHEDULE_KEY, actor: actor, expected_id: nil,
      checks: ModuleSwitch::CHECKS.fetch(LoanSchedules::SCHEDULE_KEY).transform_values { "Synthetic fixture" })
  end

  def sample_employee!(company, first_name, pay_rate: 25)
    create(:employee, company: company, first_name: first_name, last_name: "Sample", pay_rate: pay_rate)
  end

  # A loan repaid through a legacy employee deduction (path 1).
  def legacy_scheduled_loan!(employee, actor:, name: "Truck loan", amount: 100, balance: 1_000, schedule: LoanSchedules::SECOND_PAYDAY_OF_MONTH,
    tracking_mode: "balance_tracked", first_deduction_date: Date.new(2026, 1, 1))
    type = DeductionType.create!(company: employee.company, name: "#{name} #{employee.first_name}", category: "post_tax",
      sub_category: "loan", active: true)
    attributes = {
      employee: employee, company: employee.company, name: name, deduction_type: type, payment_amount: amount,
      first_deduction_date: first_deduction_date, status: "active", created_by: actor, deduction_schedule: schedule,
      tracking_mode: tracking_mode
    }
    if tracking_mode == "balance_tracked"
      attributes.merge!(original_amount: balance, current_balance: balance, opening_balance: balance, balance_as_of: Date.new(2026, 1, 1))
    end
    loan = EmployeeLoan.create!(attributes)
    EmployeeDeduction.create!(employee: employee, deduction_type: type, amount: amount, is_percentage: false, active: true)
    loan
  end

  def regular_run!(company, start_date, end_date, pay_date, **attributes)
    create(:pay_period, company: company, start_date: Date.iso8601(start_date), end_date: Date.iso8601(end_date),
      pay_date: Date.iso8601(pay_date), **attributes)
  end

  # Calculates the employees' paychecks the way run_payroll does.
  # hours: { employee => hours }, named: { employee => { loan => amount } }
  def calculate_run!(run, employees, hours: {}, named: {}, loan_deduction: {})
    run.reload
    employees.each do |employee|
      item = PayrollItem.find_or_initialize_by(pay_period_id: run.id, employee_id: employee.id)
      item.company_id = run.company_id
      item.employment_type = employee.employment_type
      item.pay_rate = employee.pay_rate
      item.hours_worked = hours.fetch(employee, 80)
      item.named_loan_payments = named.fetch(employee, {}).to_h { |loan, amount| [ loan.id.to_s, amount.to_d.to_s("F") ] }
      item.loan_deduction = loan_deduction[employee] if loan_deduction.key?(employee)
      item.employee = employee.reload
      item.calculate!
    end
    run.reload.update!(status: "calculated", calculated_at: Time.current)
    run
  end

  def approve_run!(run, actor)
    PayPeriodLifecycleService.new(pay_period: run.reload, actor: actor).approve!
  end

  def commit_run!(run, actor)
    lifecycle = PayPeriodLifecycleService.new(pay_period: run.reload, actor: actor)
    lifecycle.approve! if run.calculated?
    PayPeriodLifecycleService.new(pay_period: run.reload, actor: actor).commit!
    run.reload
  end

  def loan_row(run, employee, loan)
    item = PayrollItem.find_by!(pay_period_id: run.id, employee_id: employee.id)
    item.payroll_item_deductions.where(employee_loan_id: loan.id).sum(:amount).to_d
  end

  def schedule_line(run, loan)
    PayrollItemLoanScheduleLine.find_by!(pay_period_id: run.id, employee_loan_id: loan.id)
  end

  def owed(loan)
    LoanSchedules::Ledger.owed(loan.reload)
  end

  def dues(loan)
    EmployeeLoanScheduleEntry.where(employee_loan_id: loan.id, entry_type: "due").order(:due_month)
      .map { |entry| [ entry.due_month.iso8601, entry.amount.to_d ] }
  end

  def void_run!(run, actor)
    PayPeriodCorrectionService.void!(authorization: AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION),
      pay_period: run.reload, actor: actor, reason: "Synthetic void")
    run.reload
  end

  def decide!(run, actor, decision, covers: nil, reason: "Synthetic decision reason")
    LoanSchedules::Decisions.new(pay_period: run.reload, actor: actor).create!(decision: decision, reason: reason, covers: covers)
  end
end

RSpec.configure { |config| config.include LoanSchedulePayrollHelpers }
