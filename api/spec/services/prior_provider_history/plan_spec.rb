# frozen_string_literal: true

require "rails_helper"

RSpec.describe PriorProviderHistory::Plan do
  include ActiveSupport::Testing::TimeHelpers

  let(:company) { create(:company, historical_payroll_enabled: true) }
  let(:department) { create(:department, company: company) }
  let(:employee) { create(:employee, :salary, company: company, department: department, first_name: "Alex", last_name: "Rivera") }

  def build_payload(tax_year:, ss_wages:, medicare_wages: 200_000, additional_medicare_wages: 0)
    pay_date = Date.new(tax_year, 2, 14)
    ss_tax = (ss_wages.to_d * 0.062.to_d).round(2)
    medicare_tax = (medicare_wages.to_d * 0.0145.to_d).round(2)
    fit_tax = 20_000.to_d
    net = (medicare_wages.to_d - fit_tax - ss_tax - medicare_tax).round(2)

    check = {
      "employee_id" => employee.id,
      "source_employee_name" => employee.full_name,
      "gross_pay" => medicare_wages.to_d.to_s("F"),
      "federal_income_tax" => fit_tax.to_s("F"),
      "social_security_tax" => ss_tax.to_s("F"),
      "medicare_tax" => medicare_tax.to_s("F"),
      "pretax_deductions" => "0.0",
      "after_tax_deductions" => "0.0",
      "net_pay" => net.to_s("F"),
      "employer_social_security_tax" => ss_tax.to_s("F"),
      "employer_medicare_tax" => medicare_tax.to_s("F"),
      "employer_contributions" => "0.0",
      "fit_taxable_wages" => medicare_wages.to_d.to_s("F"),
      "social_security_taxable_wages" => ss_wages.to_d.to_s("F"),
      "social_security_taxable_tips" => "0.0",
      "medicare_taxable_wages" => medicare_wages.to_d.to_s("F"),
      "additional_medicare_taxable_wages" => additional_medicare_wages.to_d.to_s("F"),
      "non_taxable_pay" => "0.0",
      "reported_tips" => "0.0",
      "tips_paid_out" => "0.0",
      "retirement" => "0.0",
      "roth_retirement" => "0.0",
      "insurance" => "0.0",
      "loans" => "0.0",
      "earnings_breakdown" => [ { "label" => "Salary", "amount" => medicare_wages.to_d.to_s("F") } ],
      "pretax_deduction_breakdown" => [],
      "after_tax_deduction_breakdown" => [],
      "employer_contribution_breakdown" => []
    }

    totals = PriorProviderHistory::Amounts.totals([ check ]).slice(*PriorProviderHistory::Amounts::REGISTER_FIELDS)
    {
      "tax_year" => tax_year,
      "takeover_on" => Date.new(tax_year, 3, 1).iso8601,
      "provider_name" => "Previous Payroll Provider",
      "same_employer_confirmed" => true,
      "complete_history_confirmed" => true,
      "periods" => [
        {
          "key" => "period-#{tax_year}-01",
          "start_date" => Date.new(tax_year, 2, 1).iso8601,
          "end_date" => Date.new(tax_year, 2, 13).iso8601,
          "pay_date" => pay_date.iso8601,
          "source_reference" => "Paid register #{pay_date}, page 1",
          "register_totals" => totals,
          "paychecks" => [ check ]
        }
      ],
      "identities" => {
        employee.id.to_s => { "source_name" => employee.full_name, "ssn_last4" => employee.ssn_last_four }
      }
    }
  end

  it "resolves the 2027 $192,300 wage base without an AnnualTaxConfig row and prefers DB overrides" do
    travel_to(Time.utc(2027, 4, 1, 2)) do
      plan_2027 = described_class.new(company: company, payload: build_payload(tax_year: 2027, ss_wages: 192_300)).call
      expect(plan_2027).to be_ready, plan_2027.errors.inspect

      stale_cap_plan = described_class.new(company: company, payload: build_payload(tax_year: 2027, ss_wages: 184_500)).call
      expect(stale_cap_plan).not_to be_ready
      expect(stale_cap_plan.errors.join).to include("source annual FICA bases need reconciliation")

      create(:annual_tax_config, tax_year: 2027, ss_wage_base: 195_000, verification_status: "draft")
      override_plan = described_class.new(company: company, payload: build_payload(tax_year: 2027, ss_wages: 195_000)).call
      expect(override_plan).to be_ready, override_plan.errors.inspect
    end
  end

  it "fails cleanly when the tax year has no configured Social Security wage base" do
    travel_to(Time.utc(2099, 4, 1, 2)) do
      plan = described_class.new(company: company, payload: build_payload(tax_year: 2099, ss_wages: 200_000)).call
      expect(plan).not_to be_ready
      expect(plan.errors.join).to include("Configure the 2099 Social Security wage base before recording history")
    end
  end
end
