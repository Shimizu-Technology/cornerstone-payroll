# frozen_string_literal: true

require "rails_helper"

# Found in the #1606 re-check: a person with a 401(k) match whose company's
# "401(k) Employer Match" type is also saved as their own assignment. The
# assignment adds no row of its own (here $0), so the paycheck's one row of
# that type is the generated match. It was counted as the match and again as
# an independent assignment: the payday total, the posted tax and the receipt
# carried the match twice. The correction (CorrectivePayrollComponents)
# already left the generated row out; both now give one answer.
RSpec.describe "401(k) match type also saved as its own assignment" do
  include_context "corrective payroll ledger fixtures"

  let!(:match_type) do
    DeductionType.create!(company: company, name: "401(k) Employer Match", category: "employer_contribution",
      sub_category: "retirement", reporting_group: PayrollReportingGroups::GROUP_401K_PRE_TAX)
  end

  before do
    employee.update!(retirement_rate: 0.05, employer_retirement_match_rate: 0.04)
    verify_synthetic_retirement_plan!(employee, period.pay_date)
    employee.employee_deductions.create!(deduction_type: match_type, amount: 0, active: true)
  end

  def posted_employer(item)
    PayrollLiabilityEntry.where(payroll_item_id: item.id, category: "retirement_employer").sum(:amount)
  end

  it "counts the generated match once on the paycheck, the posted taxes and a correction" do
    item = original!(post_liabilities: false)
    match = item.employer_retirement_match.to_d
    expect(match).to eq(BigDecimal("36.00"))
    expect(item.payroll_item_deductions.sole).to have_attributes(deduction_type_id: match_type.id, amount: match)
    expect(PayrollComponentMirrors.independent_type_ids(item)).to include(match_type.id)

    expect(PayrollEmployerContributions.total(item)).to eq(match)
    expect(PayrollEmployerContributions.total(item, employer_fields_only: true)).to eq(match)

    PayrollLiabilityPostingService.post!(pay_period: period, actor: actor)
    expect(posted_employer(item)).to eq(match)
    expect { PayrollLiabilityPostingService.verify_employer_contributions!(item) }.not_to raise_error

    correction = issue(hours_worked: 65)
    expect(correction.employer_retirement_match.to_d).to eq(BigDecimal("3.00"))
    expect(PayrollEmployerContributions.total(correction)).to eq(BigDecimal("3.00"))
    expect(posted_employer(correction)).to eq(BigDecimal("3.00"))
    expect { PayrollLiabilityPostingService.verify_employer_contributions!(correction) }.not_to raise_error
  end

  it "keeps a real assignment of the match type when the person has no match of their own" do
    employee.update!(employer_retirement_match_rate: 0)
    employee.employee_retirement_elections.sole.update_columns(employer_match_mode: "none", employer_match_rate: 0)
    employee.employee_deductions.find_by!(deduction_type: match_type).update!(amount: 25)
    item = original!(post_liabilities: false)

    expect(item.employer_retirement_match.to_d).to eq(0)
    expect(PayrollEmployerContributions.total(item)).to eq(BigDecimal("25.00"))
  end

  it "keeps the earlier count for a paycheck calculated before the match type was recorded" do
    item = original!(post_liabilities: false)
    item.update_columns(calculation_context_snapshot: item.calculation_context_snapshot.except("built_in_employer_match_mirrors"))

    row = item.reload.payroll_item_deductions.sole
    expect(PayrollRetirementTotals.recorded_employer_match_row?(item, row)).to be(false)
    expect(PayrollEmployerContributions.total(item)).to eq(BigDecimal("72.00"))
  end

  it "counts it once in the year's total too, when another line on the paycheck can't be settled" do
    item = original!(post_liabilities: false)

    expect(AnnualPayrollSummary.new(company: company).send(:counted_once, item)).to eq(BigDecimal("36.00"))
  end

  it "keeps a saved assignment of another employer type as its own contribution" do
    other = DeductionType.create!(company: company, name: "Employer health", category: "employer_contribution", sub_category: "benefit")
    employee.employee_deductions.create!(deduction_type: other, amount: 20, active: true)
    item = original!(post_liabilities: false)

    expect(item.employer_retirement_match.to_d).to eq(BigDecimal("36.00"))
    expect(PayrollEmployerContributions.total(item)).to eq(BigDecimal("56.00"))
  end
end
