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
    item = create(:payroll_item, :salary, pay_period: period, employee: worker, pay_rate: 26_000,
      timekeeping_context_snapshot: { overtime_status: "nonexempt" })
    expect(warnings).to contain_exactly(include(code: "minimum_wage_unchecked", message: /Confirm weekly hours/))

    item.update!(timekeeping_context_snapshot: { overtime_status: "nonexempt", salary_covers_weekly_hours: 40 },
      calculation_context_snapshot: { employee: { pay_frequency: "semimonthly" } })
    expect(warnings).to contain_exactly(include(code: "minimum_wage_unchecked"))

    item.update!(timekeeping_context_snapshot: { overtime_status: "needs_review" })
    expect(warnings).to contain_exactly(include(code: "minimum_wage_unchecked"))
  end

  describe "a salary whose weekly hours or overtime status are unknown" do
    # At $9.25/hr, 60 hours a week for 52 weeks is $28,860 a year.
    let(:worker) { create(:employee, :salary, company: period.company) }

    def salary_item(pay_rate, timekeeping = {}, employee: { salary_type: "annual", pay_frequency: "biweekly" })
      create(:payroll_item, :salary, pay_period: period, employee: worker, pay_rate: pay_rate,
        timekeeping_context_snapshot: timekeeping, calculation_context_snapshot: { employee: employee })
    end

    it "does not warn when the salary clears the floor at 60 hours a week" do
      item = salary_item(48_000, { overtime_status: "nonexempt" })
      expect(warnings).to be_empty

      item.update!(pay_rate: 288_000, timekeeping_context_snapshot: {})
      expect(warnings).to be_empty
    end

    it "does not warn for a per-period salary or override that clears the floor at 60 hours" do
      item = salary_item(1_110, { overtime_status: "needs_review" }, employee: { salary_type: "per_period", pay_frequency: "biweekly" })
      expect(warnings).to be_empty

      item.update!(salary_override: 1_109.99)
      expect(warnings).to contain_exactly(include(code: "minimum_wage_unchecked"))
    end

    it "warns for a low salary with no weekly hours" do
      salary_item(26_000, { overtime_status: "nonexempt" })
      expect(warnings).to contain_exactly(include(code: "minimum_wage_unchecked", message: /Confirm weekly hours/))
    end

    it "clears the floor at exactly 60 hours and warns a cent below" do
      item = salary_item(28_860)
      expect(warnings).to be_empty

      item.update!(pay_rate: 28_859.99)
      expect(warnings).to contain_exactly(include(code: "minimum_wage_unchecked"))
    end

    it "uses configured weekly hours above 60 when the overtime status is under review" do
      item = salary_item(31_200, { overtime_status: "needs_review", salary_covers_weekly_hours: 65 })
      expect(warnings).to contain_exactly(include(code: "minimum_wage_unchecked"))

      item.update!(timekeeping_context_snapshot: { overtime_status: "needs_review", salary_covers_weekly_hours: 40 })
      expect(warnings).to be_empty
    end

    it "uses a work profile's weekly hours when the run has no overtime snapshot" do
      create(:employee_work_profile, employee: worker, company: period.company, effective_on: period.start_date,
        overtime_status: "needs_review", exemption_category: nil, salary_covers_weekly_hours: 65)
      salary_item(31_200)
      expect(warnings).to contain_exactly(include(code: "minimum_wage_unchecked"))
    end

    it "uses standard weekly hours above 60 when covered hours are blank" do
      item = salary_item(30_000, { overtime_status: "needs_review", standard_weekly_hours: 70 })
      expect(warnings).to contain_exactly(include(code: "minimum_wage_unchecked"))

      item.update!(timekeeping_context_snapshot: { overtime_status: "needs_review", standard_weekly_hours: 40 })
      expect(warnings).to be_empty
    end

    it "uses a work profile's standard weekly hours when the run has no overtime snapshot" do
      profile = create(:employee_work_profile, employee: worker, company: period.company, effective_on: period.start_date,
        overtime_status: "needs_review", exemption_category: nil, standard_weekly_hours: 70,
        daily_schedule: { "monday" => 14, "tuesday" => 14, "wednesday" => 14, "thursday" => 14, "friday" => 14 })
      salary_item(30_000)
      expect(warnings).to contain_exactly(include(code: "minimum_wage_unchecked"))

      profile.update!(standard_weekly_hours: 40, daily_schedule: { "monday" => 8, "tuesday" => 8, "wednesday" => 8, "thursday" => 8, "friday" => 8 })
      expect(warnings).to be_empty
    end

    it "uses the hours recorded on the paycheck, per week of the period" do
      # The factory period runs 14 days, so 150 hours is 75 a week.
      item = salary_item(30_000, { overtime_status: "needs_review" })
      item.update!(hours_worked: 80, overtime_hours: 70)
      expect(warnings).to contain_exactly(include(code: "minimum_wage_unchecked"))

      item.update!(hours_worked: 80, overtime_hours: 40)
      expect(warnings).to be_empty
    end

    {
      "semimonthly" => [ 1_202.50, 1_202.49 ], "weekly" => [ 555.00, 554.99 ], "monthly" => [ 2_405.00, 2_404.99 ]
    }.each do |frequency, (clears, below)|
      it "converts a #{frequency} per-period salary to a year" do
        item = salary_item(clears, { overtime_status: "needs_review" }, employee: { salary_type: "per_period", pay_frequency: frequency })
        expect(warnings).to be_empty

        item.update!(pay_rate: below)
        expect(warnings).to contain_exactly(include(code: "minimum_wage_unchecked"))
      end
    end

    it "warns when a salary override lowers an annual salary's paycheck" do
      salary_item(48_000, { overtime_status: "needs_review" }).update!(salary_override: 800)
      expect(warnings).to contain_exactly(include(code: "minimum_wage_unchecked"))
    end

    it "uses the floor effective at period end" do
      # $8.75/hr from 2020-03-01: 8.75 × 60 × 52 = $27,300.
      period.update!(start_date: Date.new(2021, 8, 18), end_date: Date.new(2021, 8, 31), pay_date: Date.new(2021, 9, 3))
      item = salary_item(27_300)
      expect(warnings).to be_empty

      item.update!(pay_rate: 27_299.99)
      expect(warnings).to contain_exactly(include(code: "minimum_wage_unchecked"))
    end

    it "checks a variable salary only through its override" do
      item = salary_item(0, { overtime_status: "needs_review" }, employee: { salary_type: "variable", pay_frequency: "biweekly" })
      expect(warnings).to contain_exactly(include(code: "minimum_wage_unchecked"))

      item.update!(salary_override: 1_110)
      expect(warnings).to be_empty

      item.update!(salary_override: 1_109.99)
      expect(warnings).to contain_exactly(include(code: "minimum_wage_unchecked"))
    end

    it "still warns when the salary basis is missing" do
      salary_item(288_000, { overtime_status: "nonexempt" }, employee: { pay_frequency: "biweekly" })
      expect(warnings).to contain_exactly(include(code: "minimum_wage_unchecked"))
    end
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
