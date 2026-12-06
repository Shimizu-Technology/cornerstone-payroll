# frozen_string_literal: true

require "rails_helper"

RSpec.describe W2FilingInputsFingerprint do
  let(:company) { create(:company, ein: "12-3456789") }
  let(:department) { create(:department, company: company) }
  let!(:employee) { create(:employee, company: company, department: department, ssn_encrypted: "123-45-6789") }

  before do
    period = create(:pay_period, :committed, company: company, start_date: Date.new(2026, 1, 1), end_date: Date.new(2026, 1, 14), pay_date: Date.new(2026, 1, 18))
    create(:payroll_item, company: company, employee: employee, pay_period: period, gross_pay: 100, reported_tips: 0)
  end

  def fingerprint
    described_class.new(company: company, year: 2026).call
  end

  it "changes when the full SSN changes, even with the same last four digits" do
    before = fingerprint
    employee.update!(ssn_encrypted: "987-65-6789")
    expect(fingerprint).not_to eq(before)
  end

  # The fingerprint reaches the browser next to the SSN's last four digits,
  # so the SSN must go in under a server-held key: with another key, the
  # same inputs give another digest.
  it "keys the SSN component, so the digest can't be recomputed without the server's key" do
    with_server_key = fingerprint
    allow(TaxIdDigest).to receive(:key).and_return("another key, not the server's".ljust(32, "x"))
    expect(fingerprint).not_to eq(with_server_key)
    expect(fingerprint).to eq(fingerprint)
  end

  it "resolves 2027 consistently with the historical $192,300 wage base and reflects DB overrides" do
    period_2027 = create(:pay_period, :committed, company: company,
      start_date: Date.new(2027, 1, 1), end_date: Date.new(2027, 1, 14), pay_date: Date.new(2027, 1, 18))
    create(:payroll_item, company: company, employee: employee, pay_period: period_2027,
      gross_pay: 200_000, reported_tips: 0, social_security_taxable_wages: 200_000,
      social_security_taxable_tips: 0, medicare_taxable_wages: 200_000)

    without_db_row = described_class.new(company: company, year: 2027).call
    config = create(:annual_tax_config, tax_year: 2027, ss_wage_base: 192_300, verification_status: "draft")
    expect(described_class.new(company: company, year: 2027).call).to eq(without_db_row)

    config.update!(ss_wage_base: 195_000)
    expect(described_class.new(company: company, year: 2027).call).not_to eq(without_db_row)
  end

  it "changes when an unknown year receives an explicit AnnualTaxConfig" do
    unknown_before = described_class.new(company: company, year: 2099).call
    create(:annual_tax_config, tax_year: 2099, ss_wage_base: 250_000, verification_status: "draft")

    expect(described_class.new(company: company, year: 2099).call).not_to eq(unknown_before)
  end
end
