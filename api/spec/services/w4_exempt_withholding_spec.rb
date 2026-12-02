# frozen_string_literal: true

require "rails_helper"

# Digital W-4 plan, sections 5.1 and 9: an exempt W-4 withholds no Guam
# income tax while FICA and Box 1 wages are unchanged, and the exempt and
# nonresident-alien flags reach snapshots and fingerprints only when true.
RSpec.describe "Exempt and nonresident-alien W-4 elections in payroll" do
  include ActiveSupport::Testing::TimeHelpers

  let(:company) { create(:company, demo: false, auto_create_fit_check: false) }
  let(:actor) { create(:user, company: company, role: "admin") }
  let(:employee) do
    create(:employee, company: company, first_name: "Rowan", last_name: "Synthetic", employment_type: "hourly",
      pay_rate: 30, pay_frequency: "biweekly", hire_date: Date.new(2026, 1, 5), readiness_gate_enforced: true)
  end
  let(:period) do
    create(:pay_period, company: company, start_date: Date.new(2026, 6, 1), end_date: Date.new(2026, 6, 14), pay_date: Date.new(2026, 6, 19))
  end

  around { |example| travel_to(Time.utc(2026, 6, 20, 2)) { example.run } }

  before do
    allow($stdout).to receive(:puts)
    load Rails.root.join("db/seeds/tax_configs.rb")
  end

  def elect!(**attributes)
    employee.employee_w4_elections.create!({ company: company, effective_on: Date.new(2026, 1, 5), filing_status: "single",
      w4_form_version: 2026, w4_signed_on: Date.new(2026, 1, 5), source: "staff", reason: "Synthetic W-4", created_by: actor }.merge(attributes))
  end

  def calculate(**item_attributes)
    item = period.payroll_items.build({ employee: employee, employment_type: "hourly", pay_rate: 30, hours_worked: 80 }.merge(item_attributes))
    PayrollCalculator.for(employee, item).calculate
    item
  end

  def money(item)
    item.attributes.slice("gross_pay", "social_security_tax", "medicare_tax", "employer_social_security_tax", "employer_medicare_tax",
      "additional_medicare_tax", "fit_taxable_wages", "social_security_taxable_wages", "medicare_taxable_wages")
  end

  it "withholds no income tax while FICA and Box 1 wages match a non-exempt paycheck" do
    elect!
    regular = calculate
    expect(regular.withholding_tax).to be_positive

    employee.employee_w4_elections.reset
    elect!(effective_on: Date.new(2026, 2, 1), w4_signed_on: Date.new(2026, 2, 1), withholding_exempt: true, exempt_tax_year: 2026)
    exempt = calculate

    expect(exempt.withholding_tax).to eq(0)
    expect(exempt.additional_withholding).to eq(0)
    expect(money(exempt)).to eq(money(regular))
    expect(exempt.fit_taxable_wages).to eq(exempt.gross_pay)
    expect(exempt.tax_rule_snapshot.fetch("w4")).to include("withholding_exempt" => true)
    expect(exempt.tax_rule_snapshot.fetch("w4")).not_to have_key("nonresident_alien")
    expect(exempt.calculation_context_snapshot.fetch("employee")).to include("withholding_exempt" => true)
  end

  it "withholds nothing on the legacy tax-table path, live and when a corrective paycheck replays the snapshot" do
    create(:tax_table)
    worker = create(:employee, company: company, first_name: "Quinn", last_name: "Synthetic", employment_type: "hourly",
      pay_rate: 30, pay_frequency: "biweekly", hire_date: Date.new(2024, 1, 1))
    legacy = create(:pay_period, company: company, start_date: Date.new(2024, 1, 1), end_date: Date.new(2024, 1, 14),
      pay_date: Date.new(2024, 1, 19))
    base = { company: company, filing_status: "single", w4_form_version: 2024, source: "staff", reason: "Synthetic W-4", created_by: actor }
    worker.employee_w4_elections.create!(base.merge(effective_on: Date.new(2024, 1, 1), w4_signed_on: Date.new(2024, 1, 1)))
    run = lambda do
      item = legacy.payroll_items.build(employee: worker, employment_type: "hourly", pay_rate: 30, hours_worked: 80)
      PayrollCalculator.for(worker, item).calculate
      item
    end
    regular = run.call
    expect(regular.tax_rule_snapshot.fetch("engine")).to eq("legacy_tax_table")
    expect(regular.withholding_tax).to be_positive

    worker.employee_w4_elections.create!(base.merge(effective_on: Date.new(2024, 1, 2), w4_signed_on: Date.new(2024, 1, 2),
      withholding_exempt: true, exempt_tax_year: 2024))
    worker.employee_w4_elections.reset
    exempt = run.call
    expect(exempt.withholding_tax).to eq(0)
    expect(money(exempt)).to eq(money(regular))

    exempt.save!
    legacy.update_columns(status: "calculated", calculated_at: Time.current)
    preview = IssueCorrectivePaycheckService.new(original_pay_period: legacy, employee: worker, corrected_inputs: { hours_worked: 90 }).preview
    expect(preview.dig(:corrected, :withholding_tax)).to eq(0)
    expect(preview.dig(:corrected, :social_security_tax)).to be > preview.dig(:original, :social_security_tax)
  end

  it "returns zero from every withholding method" do
    %w[weekly biweekly semimonthly monthly].each do |frequency|
      [ false, true ].each do |step2|
        calculator = GuamTaxCalculatorV2.new(tax_year: 2026, filing_status: "single", pay_frequency: frequency,
          w4_step2_multiple_jobs: step2, withholding_exempt: true)
        result = calculator.calculate(gross_pay: 5_000)
        expect(result.fetch(:withholding)).to eq(0)
        expect(result.fetch(:fit_taxable_wages)).to eq(5_000)
        expect(result.fetch(:social_security)).to eq(GuamTaxCalculatorV2.new(tax_year: 2026, filing_status: "single",
          pay_frequency: frequency).calculate(gross_pay: 5_000).fetch(:social_security))
      end
    end
  end

  {
    withholding_tax_override: 40,
    withholding_tax_adjustment: 15,
    additional_withholding_override: 20
  }.each do |field, amount|
    it "blocks the item when #{field} would withhold income tax from an exempt employee" do
      elect!(withholding_exempt: true, exempt_tax_year: 2026)

      expect { calculate(field => amount) }
        .to raise_error(ArgumentError, "Rowan Synthetic claimed exempt. To withhold income tax they need a new W-4.")
      expect { calculate(field => 0) }.not_to raise_error
    end
  end

  it "records a nonresident-alien election and computes Worksheet 1A as entered until staff enter the hand figure" do
    elect!
    regular = calculate
    employee.employee_w4_elections.reset
    elect!(effective_on: Date.new(2026, 2, 1), w4_signed_on: Date.new(2026, 2, 1), nonresident_alien: true)
    nonresident = calculate

    expect(nonresident.withholding_tax).to eq(regular.withholding_tax)
    expect(nonresident.tax_rule_snapshot.fetch("w4")).to include("nonresident_alien" => true)
    expect(nonresident.tax_rule_snapshot.fetch("w4")).not_to have_key("withholding_exempt")
    expect(nonresident.calculation_context_snapshot.fetch("employee")).to include("nonresident_alien" => true)
  end

  it "adds a flag to the paycheck input fingerprint only when it is true" do
    plain = elect!
    plain_fingerprint = PayrollCalculationContext.paycheck_input_fingerprint(employee: employee, pay_period: period, w4_election: plain)
    payload = nil
    allow(Digest::SHA256).to receive(:hexdigest).and_wrap_original do |original, json|
      payload = JSON.parse(json)
      original.call(json)
    end
    PayrollCalculationContext.paycheck_input_fingerprint(employee: employee, pay_period: period, w4_election: plain)
    expect(payload.fetch("w4").keys).to contain_exactly("election_id", "source", "effective_on", "w4_signed_on", "profile")

    exempt = elect!(effective_on: Date.new(2026, 2, 1), w4_signed_on: Date.new(2026, 2, 1), withholding_exempt: true, exempt_tax_year: 2026)
    exempt_fingerprint = PayrollCalculationContext.paycheck_input_fingerprint(employee: employee, pay_period: period, w4_election: exempt)
    expect(payload.fetch("w4")).to include("withholding_exempt" => true)
    expect(payload.fetch("w4")).not_to have_key("nonresident_alien")
    expect(exempt_fingerprint).not_to eq(plain_fingerprint)
  end

  it "replays an exempt paycheck from its snapshot after the employee's election changes" do
    elect!(withholding_exempt: true, exempt_tax_year: 2026)
    item = calculate
    item.save!
    period.update!(status: "calculated", calculated_at: Time.current)
    elect!(effective_on: Date.new(2026, 6, 1), w4_signed_on: Date.new(2026, 6, 1), filing_status: "married")
    employee.employee_w4_elections.reset

    preview = IssueCorrectivePaycheckService.new(original_pay_period: period, employee: employee, corrected_inputs: { hours_worked: 90 }).preview

    expect(preview.dig(:corrected, :withholding_tax)).to eq(0)
    expect(preview.dig(:corrected, :social_security_tax)).to be > preview.dig(:original, :social_security_tax)
  end
end
