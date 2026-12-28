# frozen_string_literal: true

require "rails_helper"

# Lane 5 (payroll usability): the totals a client sees while looking a payroll
# over are the numbers the commit receipt records, on a run with every kind of
# pay line a client meets.
RSpec.describe PayrollRunTotals, :portal_notifications do
  include ActiveSupport::Testing::TimeHelpers

  let(:company) { create(:company, demo: false, auto_create_fit_check: false, client_payroll_approval_required: false) }
  let(:calc_staff) { create(:user, role: "accountant", company: company) }
  let(:approve_staff) { create(:user, role: "manager", company: company) }
  let(:commit_staff) { create(:user, role: "org_admin", company: company) }
  let(:uniforms) { DeductionType.create!(company: company, name: "Uniforms", category: "post_tax", sub_category: "other") }
  let(:health) { DeductionType.create!(company: company, name: "Employer Health", category: "employer_contribution", sub_category: "benefit") }

  let(:advance) { DeductionType.create!(company: company, name: "Pay advance", category: "post_tax", sub_category: "loan") }

  def person(*traits, method:, **attrs)
    create(:employee, *traits, company: company, pay_frequency: "biweekly", allowances: 0, payment_delivery_method: method, **attrs)
  end

  let(:hourly_check) { person(:hourly, method: "paper_check", pay_rate: 25) }
  let(:salaried_deposit) { person(:salary, method: "direct_deposit", pay_rate: 52_000) }
  let(:contractor_deposit) { person(:contractor, method: "direct_deposit", pay_rate: 900) }
  let(:tips_in_check) { person(:hourly, method: "paper_check", pay_rate: 12) }
  let(:tips_in_cash) { person(:hourly, method: "direct_deposit", pay_rate: 12) }
  let(:nothing_this_time) { person(:hourly, method: "direct_deposit", pay_rate: 15) }

  before do
    create(:tax_table)
    EmployeeDeduction.create!(employee: hourly_check, deduction_type: uniforms, amount: 25, active: true)
    EmployeeDeduction.create!(employee: salaried_deposit, deduction_type: advance, amount: 60, active: true)
    EmployeeDeduction.create!(employee: salaried_deposit, deduction_type: health, amount: 120, active: true)
    EmployeeDeduction.create!(employee: nothing_this_time, deduction_type: health, amount: 120, active: true)
    ModuleSwitch.turn_on!(company, ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY, actor: commit_staff, expected_id: nil, checks: {})
  end

  def add(period, employee, **attrs)
    item = period.payroll_items.build(employee: employee, employment_type: employee.employment_type, pay_rate: employee.pay_rate, **attrs)
    PayrollCalculator.for(employee, item).calculate
    item.save!
    item
  end

  def mixed_run
    period = create(:pay_period, :calculated, company: company, start_date: Date.new(2024, 1, 1), end_date: Date.new(2024, 1, 14),
      pay_date: Date.new(2024, 1, 19), calculated_by_id: calc_staff.id, calculated_at: Time.current - 1.hour)
    add(period, hourly_check, hours_worked: 80,
      payroll_adjustments: [ { "label" => "Mileage paid back", "amount" => 45, "treatment" => "non_taxable_addition" } ])
    add(period, salaried_deposit)
    add(period, contractor_deposit, hours_worked: 0, salary_override: 900)
    add(period, tips_in_check, hours_worked: 60, reported_tips: 340)
    add(period, tips_in_cash, hours_worked: 60, reported_tips: 410, tips_paid_out: 410)
    # On unpaid leave: no hours, but the business still pays toward their health plan.
    add(period, nothing_this_time, hours_worked: 0)
    period
  end

  it "gives the receipt's totals before and after the payroll is final, on a mixed run" do
    travel_to(Time.find_zone!("Pacific/Guam").local(2024, 1, 20, 10, 30, 0)) do
      period = mixed_run
      before_final = described_class.call(period)

      PayPeriodLifecycleService.new(pay_period: period, actor: approve_staff).approve!
      PayPeriodLifecycleService.new(pay_period: period, actor: commit_staff).commit!
      receipt = period.reload.payroll_run_receipt
      expect(receipt).to be_present

      after_final = described_class.call(period)
      expect(after_final.slice(*described_class::RECEIPT_KEYS)).to eq(receipt.snapshot.fetch("totals"))
      expect(before_final).to eq(after_final)

      # The run really has every kind of line the test is about.
      expect(after_final).to include(
        "paycheck_count" => 6, "check_count" => 2, "direct_deposit_count" => 3, "no_pay_count" => 1,
        "tips_paid_out" => "410.00", "reported_tips" => "750.00", "tips_in_checks" => "340.00",
        "non_disbursed_adjustment" => "0.00"
      )
      expect(BigDecimal(after_final["employer_contributions"])).to eq(BigDecimal("240"))
      expect(BigDecimal(after_final["other_employee_deductions"])).to eq(BigDecimal("25"))
      expect(BigDecimal(after_final["loan_repayments"])).to eq(BigDecimal("60"))
      expect(BigDecimal(after_final["non_taxable_pay"])).to eq(BigDecimal("45"))
      expect(BigDecimal(after_final["employer_taxes"])).to be_positive
      expect(BigDecimal(after_final["total_payroll_cost"])).to eq(
        BigDecimal(after_final["gross_pay"]) + BigDecimal(after_final["non_taxable_pay"]) +
        BigDecimal(after_final["employer_taxes"]) + BigDecimal(after_final["employer_contributions"])
      )
      expect(BigDecimal(after_final["check_disbursement_total"]) + BigDecimal(after_final["direct_deposit_disbursement_total"]))
        .to eq(BigDecimal(after_final["net_pay"]))

      final_record = PayrollFinalRecordService.new(pay_period: period).call
      %w[gross_pay net_pay employer_taxes employer_contributions total_payroll_cost].each do |key|
        expect(BigDecimal(after_final[key])).to eq(BigDecimal(final_record.dig(:official_payroll, key.to_sym))), key
      end
    end
  end

  it "names each person's way of being paid the way the receipt counts them" do
    travel_to(Time.find_zone!("Pacific/Guam").local(2024, 1, 20, 10, 30, 0)) do
      period = mixed_run
      methods = period.payroll_items.includes(:employee).to_h { |item| [ item.employee_id, described_class.payment_method(item) ] }

      expect(methods).to eq(
        hourly_check.id => "paper_check", salaried_deposit.id => "direct_deposit", contractor_deposit.id => "direct_deposit",
        tips_in_check.id => "paper_check", tips_in_cash.id => "direct_deposit", nothing_this_time.id => "none"
      )
    end
  end

  it "matches the receipt of a correction that takes back an overpayment, and doesn't call it no pay" do
    travel_to(Time.find_zone!("Pacific/Guam").local(2024, 1, 20, 10, 30, 0)) do
      period = mixed_run
      PayPeriodLifecycleService.new(pay_period: period, actor: approve_staff).approve!
      PayPeriodLifecycleService.new(pay_period: period, actor: commit_staff).commit!

      correction_run, correction = IssueCorrectivePaycheckService.issue!(
        original_pay_period: period.reload, employee: tips_in_check, corrected_inputs: { hours_worked: 50 },
        pay_date: Date.new(2024, 1, 26), reason: "Ten hours were entered by mistake", actor: commit_staff
      )
      expect(correction.net_pay).to be_negative

      totals = described_class.call(correction_run.reload)
      expect(totals.slice(*described_class::RECEIPT_KEYS)).to eq(correction_run.payroll_run_receipt.snapshot.fetch("totals"))
      expect(totals).to include("paycheck_count" => 1, "check_count" => 0, "direct_deposit_count" => 0, "no_pay_count" => 0)
      expect(BigDecimal(totals["non_disbursed_adjustment"])).to eq(correction.net_pay)
      expect(described_class.payment_method(correction)).to eq("correction")
    end
  end

  it "leaves out reversed lines and lines of a voided run, like the receipt" do
    travel_to(Time.find_zone!("Pacific/Guam").local(2024, 1, 20, 10, 30, 0)) do
      period = mixed_run
      period.payroll_items.find_by!(employee: hourly_check)
        .update_columns(payroll_reversed_at: Time.current, payroll_reversed_by_id: commit_staff.id, payroll_reversal_reason: "Entered twice")

      expect(described_class.call(period)["paycheck_count"]).to eq(5)
      period.update_columns(correction_status: "voided")
      expect(described_class.call(period)["paycheck_count"]).to eq(0)
    end
  end
end
