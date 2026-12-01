# frozen_string_literal: true

require "rails_helper"

RSpec.describe PayrollWageWarnings do
  let(:period) { create(:pay_period) }
  let(:employee) { create(:employee, company: period.company, pay_rate: 9.24) }

  def warnings
    described_class.new(period.reload).warnings
  end

  it "warns after seven calendar days for regular payroll only" do
    period.update!(pay_date: period.end_date + 7.days)
    expect(warnings).to be_empty

    period.update!(pay_date: period.end_date + 8.days)
    expect(warnings).to contain_exactly(include(code: "late_payday", message: /22 GCA § 3201/))

    period.update!(run_purpose: "off_cycle_tips", includes_base_salary: false)
    expect(warnings).to be_empty
  end

  it "excludes corrective and supplemental runs from the regular payday warning" do
    period.update!(pay_date: period.end_date + 8.days, run_purpose: "correction")
    expect(warnings).to be_empty
    period.update!(run_purpose: "regular", cycle: "supplemental",
      corrects_pay_period: create(:pay_period, company: period.company))
    expect(warnings).to be_empty
  end

  it "checks the rate before tips and warns at $9.24 but not $9.25" do
    item = create(:payroll_item, :with_tips, pay_period: period, employee: employee, pay_rate: 9.24)
    expect(warnings).to contain_exactly(include(code: "minimum_wage", message: %r{\$9\.24/hr.*\$9\.25/hr.*Tips}))

    item.update!(pay_rate: 9.25)
    expect(warnings).to be_empty
  end

  it "checks worked rate lines and skips unused alternate rates" do
    item = create(:payroll_item, pay_period: period, employee: employee, pay_rate: 15)
    item.update!(wage_rate_hours: [
      { label: "Covered shift", rate: 9.24, regular_hours: 4 },
      { label: "Unused shift", rate: 9.00, regular_hours: 0 }
    ])
    expect(warnings).to contain_exactly(include(message: /Covered shift/))
  end

  it "also checks the saved hourly rate when an alternate rate has worked hours" do
    item = create(:payroll_item, pay_period: period, employee: employee, pay_rate: 9.24)
    item.update!(wage_rate_hours: [ { label: "Alternate shift", rate: 15, regular_hours: 4 } ])
    expect(warnings).to contain_exactly(include(message: /hourly rate.*9\.24/))
  end

  it "selects the floor effective at period end, not on payday" do
    period.update!(start_date: Date.new(2021, 8, 16), end_date: Date.new(2021, 8, 31), pay_date: Date.new(2021, 9, 6))
    create(:payroll_item, pay_period: period, employee: employee, pay_rate: 9.24)
    expect(warnings).to be_empty
  end

  it "checks a nonexempt salary equivalent and skips an exempt salary" do
    salary_employee = create(:employee, :salary, company: period.company)
    item = create(:payroll_item, :salary, pay_period: period, employee: salary_employee, pay_rate: 19_219.20,
      timekeeping_context_snapshot: { overtime_status: "nonexempt", salary_covers_weekly_hours: 40 },
      calculation_context_snapshot: { employee: { salary_type: "annual", pay_frequency: "biweekly" } })
    expect(warnings).to contain_exactly(include(message: %r{salary equivalent.*\$9\.24/hr}))

    item.update!(timekeeping_context_snapshot: { overtime_status: "exempt" })
    expect(warnings).to be_empty
  end


  it "uses a positive per-period salary override even for an annual salary" do
    worker = create(:employee, :salary, company: period.company)
    create(:payroll_item, :salary, pay_period: period, employee: worker, pay_rate: 41_600, salary_override: 300,
      timekeeping_context_snapshot: { overtime_status: "nonexempt", salary_covers_weekly_hours: 40 },
      calculation_context_snapshot: { employee: { salary_type: "annual", pay_frequency: "semimonthly" } })

    expect(warnings).to contain_exactly(include(message: %r{salary equivalent.*\$3\.46/hr}))
  end

  it "asks staff to confirm the weekly hours or salary setup when the equivalent is unknown" do
    worker = create(:employee, :salary, company: period.company)
    item = create(:payroll_item, :salary, pay_period: period, employee: worker, pay_rate: 41_600,
      timekeeping_context_snapshot: { overtime_status: "nonexempt" })
    expect(warnings).to contain_exactly(include(code: "minimum_wage_unchecked", message: /Confirm weekly hours/))

    item.update!(timekeeping_context_snapshot: { overtime_status: "nonexempt", salary_covers_weekly_hours: 40 },
      calculation_context_snapshot: { employee: { pay_frequency: "semimonthly" } })
    expect(warnings).to contain_exactly(include(code: "minimum_wage_unchecked"))

    item.update!(timekeeping_context_snapshot: { overtime_status: "needs_review" })
    expect(warnings).to contain_exactly(include(code: "minimum_wage_unchecked"))
  end

  [ { parallel_run: true }, { correction_status: "voided" } ].each do |attributes|
    it "omits lateness for #{attributes}" do
      period.update_columns(pay_date: period.end_date + 8, **attributes)
      expect(warnings).to be_empty
    end
  end

  it "skips contractor rates" do
    worker = create(:employee, :contractor, company: period.company)
    create(:payroll_item, pay_period: period, employee: worker, employment_type: "contractor", pay_rate: 5)
    expect(warnings).to be_empty
  end
end
