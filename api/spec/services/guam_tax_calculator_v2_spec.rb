# frozen_string_literal: true

require "rails_helper"

RSpec.describe GuamTaxCalculatorV2 do
  let!(:annual_config) do
    create(:annual_tax_config,
      tax_year: 2025,
      ss_wage_base: 184_500,
      ss_rate: 0.062,
      medicare_rate: 0.0145,
      additional_medicare_rate: 0.009,
      additional_medicare_threshold: 200_000,
      is_active: false)
  end
  let!(:filing_status_config) do
    create(:filing_status_config,
      annual_tax_config: annual_config,
      filing_status: "single",
      standard_deduction: 16_100)
  end

  before do
    create(:tax_bracket,
      filing_status_config: filing_status_config,
      bracket_order: 1,
      min_income: 0,
      max_income: nil,
      rate: 0.10)
  end

  it "normalizes married filing separately to the single-or-separate configuration" do
    calculator = described_class.new(
      tax_year: 2025,
      filing_status: "married_separate",
      pay_frequency: "biweekly"
    )

    expect(calculator.filing_status_config).to eq(filing_status_config)
  end

  it "uses the legacy progressive method for a verified 2025 annual configuration" do
    calculator = described_class.new(tax_year: 2025, filing_status: "single", pay_frequency: "biweekly")

    expect(calculator.rule_snapshot.fetch("withholding_method")).to eq("legacy_progressive")
    expect(calculator.calculate(gross_pay: 1_000).fetch(:withholding)).to eq(38.08)
  end

  it "refuses live 2027 initialization even when standard-only rules were marked verified directly" do
    config = AnnualTaxConfig.create_from_previous(2027, source_year: 2025)
    config.update_columns(verification_status: "verified", verified_at: Time.current, verified_by: "manual update")

    expect {
      described_class.new(tax_year: 2027, filing_status: "single", pay_frequency: "biweekly")
    }.to raise_error(AnnualTaxConfig::UnverifiedTaxYearError, /2027 tax tables have not been verified/)
  end

  it "refuses live initialization for unsupported 2028 even when standard-only rules were marked verified directly" do
    config = AnnualTaxConfig.create_from_previous(2028, source_year: 2025)
    config.update_columns(verification_status: "verified", verified_at: Time.current, verified_by: "manual update")

    expect {
      described_class.new(tax_year: 2028, filing_status: "single", pay_frequency: "biweekly")
    }.to raise_error(AnnualTaxConfig::UnverifiedTaxYearError, /2028 withholding can't be verified yet.*Worksheet 1A/)
  end

  it "rejects a bracketless 2027 seed marked verified outside the model" do
    load Rails.root.join("db/seeds/tax_config_2027_draft.rb")
    config = AnnualTaxConfig.for_year(2027)
    config.update_columns(verification_status: "verified", verified_at: Time.current, verified_by: "manual update")

    expect(AnnualTaxConfig.current(2027)).to be_nil
    expect(AnnualTaxConfig.current("2027")).to be_nil
    expect {
      described_class.new(tax_year: 2027, filing_status: "single", pay_frequency: "biweekly")
    }.to raise_error(AnnualTaxConfig::UnverifiedTaxYearError, /2027 tax tables have not been verified/)
  end

  it "returns the committed taxable bases and separate Additional Medicare amount" do
    calculator = described_class.new(
      tax_year: 2025,
      filing_status: "single",
      pay_frequency: "biweekly"
    )

    result = calculator.calculate(
      gross_pay: 3_000,
      reported_tips: 500,
      ytd_gross: 199_000,
      ytd_ss_taxable_wages: 184_000,
      ytd_medicare_wages: 199_000
    )

    expect(result[:social_security_taxable_wages]).to eq(500.00)
    expect(result[:social_security_taxable_tips]).to eq(0.00)
    expect(result[:medicare_taxable_wages]).to eq(3_000.00)
    expect(result[:additional_medicare_taxable_wages]).to eq(2_000.00)
    expect(result[:additional_medicare]).to eq(18.00)
  end

  it "preserves signed wage and tip buckets for correction entries" do
    calculator = described_class.new(
      tax_year: 2025,
      filing_status: "single",
      pay_frequency: "biweekly"
    )

    result = calculator.calculate(
      gross_pay: -300,
      reported_tips: -200,
      ytd_ss_taxable_wages: 1_000,
      ytd_medicare_wages: 1_000
    )

    expect(result[:social_security_taxable_wages]).to eq(-100.00)
    expect(result[:social_security_taxable_tips]).to eq(-200.00)
    expect(result[:social_security]).to eq(-18.60)
  end

  it "replays a committed rule snapshot after the source tax configuration changes" do
    original = described_class.new(
      tax_year: 2025,
      filing_status: "single",
      pay_frequency: "biweekly"
    )
    snapshot = original.rule_snapshot
    expected = original.calculate(gross_pay: 3_000, ytd_gross: 50_000)

    annual_config.update!(
      ss_rate: 0.01,
      medicare_rate: 0.02,
      additional_medicare_rate: 0.03
    )
    filing_status_config.update!(standard_deduction: 1)
    filing_status_config.tax_brackets.first.update!(rate: 0.50)

    replay = described_class.new(
      tax_year: 2025,
      filing_status: "single",
      pay_frequency: "biweekly",
      rule_snapshot: snapshot
    )

    expect(replay.calculate(gross_pay: 3_000, ytd_gross: 50_000)).to eq(expected)
    expect(replay.rule_snapshot).to eq(snapshot)
  end

  it "replays retained legacy evidence for 2027 from its snapshot alone" do
    original = described_class.new(tax_year: 2025, filing_status: "single", pay_frequency: "biweekly")
    snapshot = original.rule_snapshot.merge("tax_year" => 2027)

    replay = described_class.new(tax_year: 2027, filing_status: "single", pay_frequency: "biweekly", rule_snapshot: snapshot)

    expect(replay.calculate(gross_pay: 3_000)).to eq(original.calculate(gross_pay: 3_000))
    expect(replay.rule_snapshot).to eq(snapshot)
  end

  it "blocks pre-2020 W-4 forms instead of silently applying modern rules" do
    expect {
      described_class.new(
        tax_year: 2025,
        filing_status: "single",
        pay_frequency: "biweekly",
        w4_form_version: 2019
      )
    }.to raise_error(ArgumentError, /Pre-2020 Form W-4/)
  end
end
