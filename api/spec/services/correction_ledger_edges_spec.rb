# frozen_string_literal: true

require "rails_helper"

# p2.33: corrective paychecks must never leave year-to-date Social Security,
# Medicare or the corrected paycheck itself wrong.
RSpec.describe "Corrective paycheck ledger edges", :check_write_guard do
  let!(:tax_table) { create(:tax_table, tax_year: 2026, ss_wage_base: 184_500) }
  let(:company) { create(:company, auto_create_fit_check: false) }
  let(:employee) { create(:employee, company: company, department: create(:department, company: company), pay_rate: 15) }
  let(:actor) { create(:user, company: company, role: "admin") }
  let(:authorization) { AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION) }

  def period(date)
    day = Date.parse(date)
    create(:pay_period, :committed, company: company, start_date: day - 18, end_date: day - 5, pay_date: day)
  end

  def commit_item(period, gross, **attributes)
    item = period.payroll_items.build(employee: employee, company: company, employment_type: "hourly", pay_rate: 15,
      hours_worked: 0, bonus: gross, **attributes)
    PayrollCalculator.for(employee, item).calculate
    item.save!
    employee.ytd_totals_for(2026).add_payroll_item!(item)
    CompanyYtdTotal.find_or_create_by!(company: company, year: 2026).add_payroll_item!(item)
    item.reload
  end

  def correct!(original, inputs, pay_date)
    IssueCorrectivePaycheckService.issue!(original_pay_period: original.pay_period, employee: employee,
      corrected_inputs: inputs, pay_date: pay_date, reason: "Verified corrected amount", actor: actor)
  end

  def void!(pay_period)
    PayPeriodCorrectionService.void!(authorization: authorization, pay_period: pay_period, actor: actor,
      reason: "Reverse this correction", acknowledge_later_runs: true)
  end

  def year_ledger
    EmployeeYearFicaContext.reportable_items(employee: employee, year: 2026)
  end

  describe "voiding an earlier correction after a later one moved the Social Security cap" do
    let!(:original) { commit_item(period("2026-06-05"), 180_000) }

    it "refuses, names the later correction to void first, and works in the right order" do
      first_period, first = correct!(original, { bonus: 186_000 }, "2026-06-12")
      second_period, second = correct!(original, { bonus: 182_000 }, "2026-06-19")
      expect(first.social_security_taxable_wages).to eq(4_500)
      expect(second.social_security_taxable_wages).to eq(-2_500)
      ytd = employee.ytd_totals_for(2026).reload.attributes

      expect { void!(first_period) }.to raise_error(PayPeriodCorrectionService::InvalidStateError) { |error|
        expect(error.message).to include(employee.full_name, "corrective paycheck paid Jun 19, 2026", "Void that one first")
      }
      expect(first_period.reload).not_to be_voided
      expect(employee.ytd_totals_for(2026).reload.attributes).to eq(ytd)

      void!(second_period)
      void!(first_period)
      expect(year_ledger.sum(:medicare_taxable_wages)).to eq(180_000)
      expect(year_ledger.sum(:social_security_taxable_wages)).to eq(180_000)
      expect(year_ledger.sum(:social_security_tax)).to eq(11_160)
      expect(year_ledger.sum(:employer_social_security_tax)).to eq(11_160)
      expect(employee.ytd_totals_for(2026).reload.social_security_tax).to eq(11_160)
    end

    it "still voids one that leaves too little taxed, and the next paycheck collects the rest" do
      over_cap = commit_item(period("2026-05-22"), 6_000)
      expect(over_cap.social_security_taxable_wages).to eq(4_500)
      first_period, = correct!(original, { bonus: 178_000 }, "2026-06-12")
      correct!(original, { bonus: 177_000 }, "2026-06-19")
      expect(year_ledger.sum(:social_security_taxable_wages)).to eq(183_000)
      expect { void!(first_period) }.not_to raise_error
      expect(year_ledger.sum(:medicare_taxable_wages)).to eq(185_000)
      expect(year_ledger.sum(:social_security_taxable_wages)).to eq(183_500)
      following = commit_item(period("2026-07-03"), 2_000)
      expect(following.social_security_taxable_wages).to eq(1_000)
      expect(year_ledger.sum(:social_security_taxable_wages)).to eq(184_500)
    end

    it "still voids a later correction, or one that leaves the year under the cap" do
      first_period, = correct!(original, { bonus: 181_000 }, "2026-06-12")
      second_period, = correct!(original, { bonus: 180_500 }, "2026-06-19")
      expect { void!(first_period) }.not_to raise_error
      expect(year_ledger.sum(:medicare_taxable_wages)).to eq(179_500)
      expect(year_ledger.sum(:social_security_taxable_wages)).to eq(179_500)
      expect { void!(second_period) }.not_to raise_error
      expect(year_ledger.sum(:social_security_taxable_wages)).to eq(180_000)
    end
  end

  describe "a corrected paycheck that would pay less than zero" do
    let!(:original) do
      commit_item(period("2026-03-06"), 2_000, withholding_tax_override: 0,
        custom_deductions: [ { "label" => "Garnishment", "amount" => 1_800 } ])
    end

    before { commit_item(period("2026-03-20"), 190_000) }

    it "refuses with the shortfall and a next step, and saves nothing" do
      expect(original).to have_attributes(gross_pay: 2_000, social_security_tax: 124, medicare_tax: 29, net_pay: 47)
      expect {
        IssueCorrectivePaycheckService.preview(original_pay_period: original.pay_period, employee: employee, corrected_inputs: { bonus: 1_000 })
      }.to raise_error(IssueCorrectivePaycheckService::InvalidInputError) { |error|
        expect(error.message).to include("$62.00", "below zero", "Garnishment")
      }
      expect { correct!(original, { bonus: 1_000 }, "2026-03-27") }.to raise_error(IssueCorrectivePaycheckService::InvalidInputError, /\$62\.00/)
      expect(original.pay_period.supplemental_pay_periods).to be_empty
    end

    it "allows the same cut once the deduction leaves room, and negative differences still work" do
      preview = IssueCorrectivePaycheckService.preview(original_pay_period: original.pay_period, employee: employee,
        corrected_inputs: { bonus: 1_000, custom_deductions: [ { "label" => "Garnishment", "amount" => 850 } ] })
      expect(preview[:corrected][:net_pay].to_d).to be >= 0
      expect(preview[:deltas][:net_pay].to_d).to be_negative
      _, correction = correct!(original, { bonus: 1_000, custom_deductions: [ { "label" => "Garnishment", "amount" => 850 } ] }, "2026-03-27")
      expect(correction.gross_pay).to eq(-1_000)
      expect(correction.social_security_tax).to eq(0)
    end
  end
end
