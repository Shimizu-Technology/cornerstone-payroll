# frozen_string_literal: true

require "rails_helper"

RSpec.describe W2GuPreflightValidator do
  let(:company) { create(:company, ein: "98-7654321") }
  let(:employee) { create(:employee, company: company, department: create(:department, company: company), first_name: "Ana", middle_name: nil, last_name: "Cruz") }

  before do
    period = create(:pay_period, :committed, company: company, start_date: Date.new(2026, 2, 17), end_date: Date.new(2026, 3, 3), pay_date: Date.new(2026, 3, 6))
    create(:payroll_item, company: company, employee: employee, pay_period: period, gross_pay: 2_000, net_pay: 1_600,
      social_security_taxable_wages: 2_000, social_security_taxable_tips: 0, medicare_taxable_wages: 2_000, fit_taxable_wages: 2_000)
  end

  # IRS General Instructions for Forms W-2 and W-3 (2026), Box 14b: with tips
  # from more than two occupations, any two codes go on the W-2.
  it "does not block an employee with tips from more than two occupations" do
    %w[303 101 000].each { |code| create(:employee_tipped_occupation, employee: employee, occupation_code: code) }

    result = described_class.new(company: company, year: 2026).run

    expect(result[:findings].map { |finding| finding[:code] }).not_to include(a_string_matching(/OCCUPATION/))
    expect(result[:findings].select { |finding| finding[:employee_id] == employee.id && finding[:severity] == "blocking" }).to be_empty
  end

  it "treats 2027 and historical-only years as configured without an AnnualTaxConfig row and blocks unknown years" do
    result_2027 = described_class.new(company: company, year: 2027).run
    expect(result_2027[:findings].map { |finding| finding[:code] }).not_to include("W2_RULE_YEAR_UNCONFIGURED")

    result_2019 = described_class.new(company: company, year: 2019).run
    expect(result_2019[:findings].map { |finding| finding[:code] }).not_to include("W2_RULE_YEAR_UNCONFIGURED")

    result_2099 = described_class.new(company: company, year: 2099).run
    expect(result_2099[:findings]).to include(a_hash_including(severity: "blocking", code: "W2_RULE_YEAR_UNCONFIGURED"))

    create(:annual_tax_config, tax_year: 2099, ss_wage_base: 250_000, verification_status: "draft")
    configured_2099 = described_class.new(company: company, year: 2099).run
    expect(configured_2099[:findings].map { |finding| finding[:code] }).not_to include("W2_RULE_YEAR_UNCONFIGURED")
  end
end
