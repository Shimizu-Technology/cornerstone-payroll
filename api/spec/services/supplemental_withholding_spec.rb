# frozen_string_literal: true

require "rails_helper"

# Issue #1057. Expected amounts are the worked examples in the pay-rule
# defaults research (Dec 7, 2026): 2026 Pub. 15-T Worksheet 1A, single, no
# W-4 adjustments, biweekly, $8,600 adjustment. Earlier 2026 paychecks are
# calculated and committed in date order (the annual FICA ledger checks each
# one); 2025 history and eligibility-only cases are saved directly.
RSpec.describe SupplementalWithholding do
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization) }
  let(:department) { create(:department, company: company) }
  let(:employee) do
    create(:employee, company: company, department: department, filing_status: "single", pay_frequency: "biweekly",
      employment_type: "hourly", pay_rate: 15)
  end
  let(:actor) { create(:user, company: company, organization: organization, role: :org_admin) }

  before do
    allow($stdout).to receive(:puts)
    load Rails.root.join("db/seeds/tax_configs.rb")
    elect!
  end

  def elect!(effective_on: Date.new(2025, 1, 1), **attributes)
    employee.employee_w4_elections.create!({ company: company, effective_on: effective_on, filing_status: "single",
      w4_form_version: 2026, w4_signed_on: effective_on, source: "staff", reason: "Synthetic W-4" }.merge(attributes))
  end

  def run!(pay_date, purpose: "regular", status: "draft", start_date: nil, end_date: nil, **attributes)
    end_date ||= pay_date - 6
    start_date ||= end_date - 13
    create(:pay_period, company: company, start_date: start_date, end_date: end_date, pay_date: pay_date,
      run_purpose: purpose, includes_base_salary: purpose == "regular", includes_recurring_items: purpose == "regular",
      status: status, committed_at: status == "committed" ? Time.current : nil, **attributes)
  end

  # A prior-year or eligibility-only paycheck saved as if already calculated.
  def saved_paycheck!(pay_date, fit:, withheld:, purpose: "regular", status: "committed", bonus: 0, extra: 0, **run)
    period = run!(pay_date, purpose: purpose, status: status, **run)
    item = create(:payroll_item, employee: employee, pay_period: period, company: company)
    item.update_columns(gross_pay: fit, fit_taxable_wages: fit, withholding_tax: withheld, bonus: bonus,
      additional_withholding: extra)
    item
  end

  # A 2026 paycheck calculated and committed: 80 hours × $15 = $1,200.
  def paycheck!(pay_date, hours: 80, rate: 15, bonus: 0, purpose: "regular", **run)
    period = purpose == "regular" ? run!(pay_date, **run) : supplemental_run!(pay_date, purpose: purpose)
    item = calculate!(period, hours_worked: hours, pay_rate: rate, bonus: bonus)
    period.update_columns(status: "committed", committed_at: Time.current)
    item
  end

  def supplemental_run!(pay_date = Date.new(2026, 11, 20), purpose: "bonus", **attributes)
    run!(pay_date, purpose: purpose, start_date: pay_date - 5, end_date: pay_date - 1, **attributes)
  end

  def calculate!(period, **inputs)
    item = create(:payroll_item, employee: employee, pay_period: period, company: company,
      hours_worked: 0, overtime_hours: 0, pay_rate: 15, **inputs)
    recalculate!(item)
  end

  def recalculate!(item)
    PayrollCalculator.for(employee, item).calculate
    item.save!
    item
  end

  def snapshot(item)
    item.tax_rule_snapshot.fetch(described_class::SNAPSHOT_KEY)
  end

  def standard_withholding(wages)
    GuamTaxCalculatorV2.new(tax_year: 2026, filing_status: "single", pay_frequency: "biweekly").calculate_withholding(wages.to_d)
  end

  def company_method!(method)
    base = ClientOperatingProfiles::LegacyProfileBuilder.attributes_for(company, effective_on: Date.new(2026, 1, 1))
    ClientOperatingProfile.create!(base.merge(version: 1,
      options: base.fetch(:options).deep_merge("withholding" => { "supplemental_method" => method })))
  end

  it "reproduces the worksheet amounts the examples rest on" do
    expect(standard_withholding(1_200)).to eq(60.15)
    expect(standard_withholding(1_450)).to eq(90.15)
    expect(standard_withholding(5_000)).to eq(766.69)
    expect(standard_withholding(15_000)).to eq(3_832.09)
    expect(standard_withholding(800)).to eq(18.08)
    expect(standard_withholding(1_950)).to eq(150.15)
    # Today: the bonus annualized alone.
    expect(standard_withholding(250)).to eq(0)
    expect(standard_withholding(10_000)).to eq(2_096.31)
  end

  describe "worked examples" do
    it "A: $250 bonus after $1,200 regular pay withholds $55.00 flat (today $0.00), leaving FICA and wages unchanged" do
      regular = paycheck!(Date.new(2026, 11, 6))
      expect(regular).to have_attributes(fit_taxable_wages: 1_200, withholding_tax: 60.15)
      item = calculate!(supplemental_run!, bonus: 250)

      expect(item.withholding_tax).to eq(55.00)
      expect(item).to have_attributes(fit_taxable_wages: 250, social_security_tax: 15.50, medicare_tax: 3.63)
      expect(snapshot(item)).to include("method_used" => "flat_rate", "requested_method" => "flat_rate",
        "method_withholding" => "55.0", "flat_rate" => "0.22")
      expect(snapshot(item).dig("method_resolution", "source")).to eq("platform")
      expect(snapshot(item).dig("eligibility", "pay_date")).to eq("2026-11-06")
      expect(described_class.explanation(snapshot(item)).first)
        .to eq("Flat 22% of $250.00 = $55.00. Eligible: income tax withheld from regular pay on 2026-11-06.")
    end

    it "A: aggregate withholds $90.15 on $1,450 less $60.15 = $30.00" do
      company_method!("aggregate")
      source = paycheck!(Date.new(2026, 11, 6))
      item = calculate!(supplemental_run!, bonus: 250)

      expect(item.withholding_tax).to eq(30.00)
      expect(snapshot(item)).to include("method_used" => "aggregate", "aggregate_source_payroll_item_id" => source.id)
      expect(snapshot(item).fetch("aggregate")).to include("total_wages" => "1450.0", "total_tax" => "90.15",
        "regular_withheld" => "60.15", "source_period" => "preceding")
      expect(snapshot(item).dig("method_resolution", "source")).to eq("client")
      expect(described_class.explanation(snapshot(item)).first)
        .to eq("Aggregate: $1,450.00 (regular pay of 2026-11-06 + this payment) → $90.15, less $60.15 already withheld = $30.00.")
    end

    it "B: $10,000 bonus after $5,000 regular pay: flat $2,200.00, aggregate $3,065.40 (today $2,096.31)" do
      regular = paycheck!(Date.new(2026, 11, 6), rate: 62.5)
      expect(regular).to have_attributes(fit_taxable_wages: 5_000, withholding_tax: 766.69)
      expect(calculate!(supplemental_run!, bonus: 10_000).withholding_tax).to eq(2_200.00)

      company_method!("aggregate")
      expect(calculate!(supplemental_run!(Date.new(2026, 11, 21)), bonus: 10_000).withholding_tax).to eq(3_065.40)
    end

    it "C: a $25,000 bonus crossing $1M after $990,000 withholds $2,200.00 + $5,550.00 = $7,750.00" do
      paycheck!(Date.new(2026, 6, 5), hours: 0, bonus: 990_000, purpose: "bonus")
      paycheck!(Date.new(2026, 11, 6))
      item = calculate!(supplemental_run!, bonus: 25_000)

      expect(item.withholding_tax).to eq(7_750.00)
      expect(snapshot(item)).to include("ytd_supplemental_before" => "990000.0", "mandatory_wages" => "15000.0",
        "mandatory_withholding" => "5550.0", "method_wages" => "10000.0", "method_withholding" => "2200.0")
      expect(described_class.explanation(snapshot(item)).last)
        .to eq("Mandatory 37% on $15,000.00 over the $1,000,000 supplemental limit = $5,550.00.")
    end

    it "C: an aggregate company withholds the first $10,000 by aggregate plus $5,550.00" do
      company_method!("aggregate")
      paycheck!(Date.new(2026, 6, 5), hours: 0, bonus: 990_000, purpose: "bonus")
      paycheck!(Date.new(2026, 11, 6), rate: 62.5)

      expect(calculate!(supplemental_run!, bonus: 25_000).withholding_tax).to eq(3_065.40 + 5_550.00)
    end

    it "D: no regular withholding in 2025 or 2026 falls back to aggregate: $18.08 on $800" do
      saved_paycheck!(Date.new(2025, 11, 7), fit: 300, withheld: 0)
      regular = paycheck!(Date.new(2026, 11, 6), hours: 20)
      expect(regular).to have_attributes(fit_taxable_wages: 300, withholding_tax: 0)
      item = calculate!(supplemental_run!, bonus: 500)

      expect(item.withholding_tax).to eq(18.08)
      expect(snapshot(item)).to include("requested_method" => "flat_rate", "method_used" => "aggregate",
        "fallback_reason" => "flat_rate_not_eligible")
      expect(described_class.explanation(snapshot(item)))
        .to include("Aggregate (flat rate not allowed: no income tax withheld from regular pay in 2025 or 2026).")
    end

    it "E: a second $500 bonus in the period subtracts both earlier withholdings: $150.15 − $60.15 − $30.00 = $60.00" do
      company_method!("aggregate")
      paycheck!(Date.new(2026, 11, 6))
      first = calculate!(supplemental_run!, bonus: 250)
      first.pay_period.update_columns(status: "calculated")
      second = calculate!(supplemental_run!, bonus: 500)

      expect(first.withholding_tax).to eq(30.00)
      expect(second.withholding_tax).to eq(60.00)
      expect(snapshot(second).fetch("aggregate")).to include("prior_payroll_item_ids" => [ first.id ],
        "prior_supplemental_wages" => "250.0", "prior_supplemental_withheld" => "30.0", "total_tax" => "150.15")
    end

    it "E: the flat rate on the second bonus is $110.00" do
      paycheck!(Date.new(2026, 11, 6))
      calculate!(supplemental_run!, bonus: 250)

      expect(calculate!(supplemental_run!, bonus: 500).withholding_tax).to eq(110.00)
    end

    it "F: with no regular pay yet this year an aggregate company taxes the bonus alone, warns, and offers the flat rate" do
      company_method!("aggregate")
      saved_paycheck!(Date.new(2025, 12, 19), fit: 1_200, withheld: 60.15)
      period = supplemental_run!(Date.new(2026, 1, 9))
      item = calculate!(period, bonus: 250)

      expect(item.withholding_tax).to eq(0)
      expect(snapshot(item)).to include("method_used" => "standalone", "warning" => described_class::STANDALONE_WARNING)
      expect(described_class.explanation(snapshot(item))).to include(
        "No regular pay in 2026 to combine with, so it withholds $0. Review the warning or enter an override.",
        "Flat 22% is allowed for this employee (withholding on 2025-12-19); set it on this run if you want it."
      )
      expect(PayrollWageWarnings.new(period).warnings.map { |warning| warning.fetch(:code) })
        .to include(PayrollWageWarnings::SUPPLEMENTAL_STANDALONE)
    end

    it "F: a flat-rate company uses 22% from last year's withholding" do
      saved_paycheck!(Date.new(2025, 12, 19), fit: 1_200, withheld: 60.15)

      expect(calculate!(supplemental_run!(Date.new(2026, 1, 9)), bonus: 250).withholding_tax).to eq(55.00)
    end

    it "G: an exempt W-4 withholds $0.00 under either method" do
      elect!(withholding_exempt: true, exempt_tax_year: 2026, effective_on: Date.new(2026, 1, 1))
      saved_paycheck!(Date.new(2025, 11, 7), fit: 1_200, withheld: 60.15)
      item = calculate!(supplemental_run!, bonus: 250)

      expect(item.withholding_tax).to eq(0)
      expect(snapshot(item)).to include("method_used" => "exempt")
    end
  end

  describe "flat-rate eligibility" do
    def eligibility_for(period)
      described_class.new(payroll_item: PayrollItem.new(pay_period: period), employee: employee, pay_period: period)
        .send(:flat_rate_eligibility)
    end

    let(:period) { supplemental_run! }

    it "counts withholding in the prior year only" do
      saved_paycheck!(Date.new(2025, 3, 7), fit: 1_200, withheld: 60.15)
      expect(eligibility_for(period)).to include("eligible" => true, "pay_date" => "2025-03-07")
    end

    it "ignores withholding from before the prior year" do
      saved_paycheck!(Date.new(2024, 12, 20), fit: 1_200, withheld: 60.15)
      expect(eligibility_for(period)).to eq("eligible" => false)
    end

    it "doesn't count withholding taken only from supplemental payments" do
      saved_paycheck!(Date.new(2026, 6, 5), fit: 5_000, withheld: 1_100, purpose: "bonus", start_date: Date.new(2026, 6, 1), end_date: Date.new(2026, 6, 4))
      expect(eligibility_for(period)).to eq("eligible" => false)
    end

    it "doesn't count a combined paycheck where only the bonus caused withholding (Example D's $300 + $500)" do
      combined = paycheck!(Date.new(2026, 11, 6), hours: 20, bonus: 500)
      expect(combined).to have_attributes(fit_taxable_wages: 800, withholding_tax: 18.08)

      expect(eligibility_for(period)).to eq("eligible" => false)
      # Falls back to aggregate with that paycheck: $72.15 on $1,300 less $18.08.
      expect(calculate!(period, bonus: 500).withholding_tax).to eq(54.07)
    end

    it "counts a combined paycheck whose regular wages alone withheld" do
      paycheck!(Date.new(2026, 11, 6), bonus: 500)

      expect(eligibility_for(period)).to include("eligible" => true, "basis" => "regular_only_recomputed")
    end

    it "counts Step 4(c) extra withholding when the table withheld $0" do
      saved_paycheck!(Date.new(2026, 11, 6), fit: 300, withheld: 0, extra: 10)
      expect(eligibility_for(period)).to include("eligible" => true, "basis" => "step_4c")
    end

    it "ignores a voided run and an uncommitted run" do
      saved_paycheck!(Date.new(2026, 11, 6), fit: 1_200, withheld: 60.15).pay_period
        .update_columns(correction_status: "voided", voided_at: Time.current, void_reason: "Synthetic void")
      saved_paycheck!(Date.new(2026, 10, 23), fit: 1_200, withheld: 60.15, status: "calculated")
      expect(eligibility_for(period)).to eq("eligible" => false)
    end

    it "counts imported history only without a bonus amount" do
      saved_paycheck!(Date.new(2026, 10, 9), fit: 1_700, withheld: 120, bonus: 500)
      expect(eligibility_for(period)).to eq("eligible" => false)

      saved_paycheck!(Date.new(2026, 9, 25), fit: 1_200, withheld: 60.15)
      expect(eligibility_for(period)).to include("eligible" => true, "pay_date" => "2026-09-25")
    end

    it "doesn't count another company's paychecks" do
      other = create(:company, organization: organization)
      other_period = create(:pay_period, company: other, start_date: Date.new(2026, 10, 18), end_date: Date.new(2026, 10, 31),
        pay_date: Date.new(2026, 11, 6), status: "committed", committed_at: Time.current)
      other_employee = create(:employee, company: other, department: create(:department, company: other))
      create(:payroll_item, employee: other_employee, pay_period: other_period, company: other)
        .update_columns(fit_taxable_wages: 1_200, withholding_tax: 60.15)

      expect(eligibility_for(period)).to eq("eligible" => false)
    end
  end

  describe "aggregate source" do
    it "uses the current payroll period's regular paycheck while it is still a calculated draft" do
      company_method!("aggregate")
      paycheck!(Date.new(2026, 11, 6), rate: 62.5)
      current_period = run!(Date.new(2026, 12, 4), start_date: Date.new(2026, 11, 15), end_date: Date.new(2026, 11, 28))
      current = calculate!(current_period, hours_worked: 80)
      current_period.update_columns(status: "calculated")
      item = calculate!(supplemental_run!, bonus: 250)

      expect(snapshot(item).fetch("aggregate")).to include("source_payroll_item_id" => current.id, "source_period" => "current")
      expect(item.withholding_tax).to eq(30.00)
    end

    it "never switches an aggregate company to the flat rate on its own" do
      company_method!("aggregate")
      saved_paycheck!(Date.new(2025, 12, 19), fit: 1_200, withheld: 60.15)
      item = calculate!(supplemental_run!(Date.new(2026, 1, 9)), bonus: 10_000)

      expect(snapshot(item)).to include("requested_method" => "aggregate", "method_used" => "standalone")
      expect(item.withholding_tax).to eq(standard_withholding(10_000))
      # It withholds, so approval doesn't wait on a review.
      expect(snapshot(item)).not_to have_key("warning")
      expect(described_class.explanation(snapshot(item))).to include("No regular pay in 2026 to combine with, so it was taxed on its own.")
      expect(PayrollWageWarnings.new(item.pay_period).warnings).to be_empty
    end
  end

  describe "mandatory 37%" do
    def prior_supplemental!(amount, purpose: "bonus", pay_date: Date.new(2026, 6, 5))
      paycheck!(pay_date, hours: 0, bonus: amount, purpose: purpose)
    end

    it "doesn't apply to a payment entirely under the limit" do
      prior_supplemental!(900_000)
      paycheck!(Date.new(2026, 11, 6))
      item = calculate!(supplemental_run!, bonus: 25_000)

      expect(item.withholding_tax).to eq(5_500.00)
      expect(snapshot(item)).to include("mandatory_withholding" => "0.0")
    end

    it "applies to the whole of a payment after an earlier run crossed the limit" do
      prior_supplemental!(1_010_000)
      paycheck!(Date.new(2026, 11, 6))

      expect(calculate!(supplemental_run!, bonus: 1_000).withholding_tax).to eq(370.00)
    end

    it "counts back pay and regular-run bonuses toward the limit, but not tips" do
      prior_supplemental!(600_000, purpose: "adjustment")
      paycheck!(Date.new(2026, 7, 10), bonus: 399_000)
      tips_period = supplemental_run!(Date.new(2026, 8, 7), purpose: "off_cycle_tips")
      calculate!(tips_period, reported_tips: 50_000)
      tips_period.update_columns(status: "committed", committed_at: Time.current)
      paycheck!(Date.new(2026, 11, 6))
      item = calculate!(supplemental_run!, bonus: 2_000)

      expect(snapshot(item)).to include("ytd_supplemental_before" => "999000.0", "mandatory_wages" => "1000.0")
      expect(item.withholding_tax).to eq(220.00 + 370.00)
    end

    it "reduces the year-to-date by a pre-tax deferral taken from the bonus" do
      prior_supplemental!(1_000_000).update_columns(fit_taxable_wages: 990_000)
      paycheck!(Date.new(2026, 11, 6))
      item = calculate!(supplemental_run!, bonus: 10_000)

      expect(snapshot(item)).to include("ytd_supplemental_before" => "990000.0", "mandatory_withholding" => "0.0")
    end

    it "still applies to an exempt employee" do
      elect!(withholding_exempt: true, exempt_tax_year: 2026, effective_on: Date.new(2026, 1, 1))
      prior = prior_supplemental!(1_010_000)
      expect(prior.withholding_tax).to eq(3_700.00)
      item = calculate!(supplemental_run!, bonus: 1_000)

      expect(item.withholding_tax).to eq(370.00)
      # All of it is over the limit, so the mandatory rate is the whole amount.
      expect(snapshot(item)).to include("method_used" => "mandatory_only", "mandatory_withholding" => "370.0")
    end

    it "is a floor an override or a negative adjustment can't go below" do
      prior_supplemental!(1_010_000)
      paycheck!(Date.new(2026, 11, 6))
      item = create(:payroll_item, employee: employee, pay_period: supplemental_run!, company: company,
        hours_worked: 0, pay_rate: 15, bonus: 1_000, withholding_tax_override: 100)

      expect { recalculate!(item) }.to raise_error(ArgumentError, /can't be less than \$370\.00/)
      item.withholding_tax_override = nil
      item.withholding_tax_adjustment = -50
      expect { recalculate!(item) }.to raise_error(ArgumentError, /can't be less than \$370\.00/)
      item.withholding_tax_adjustment = 0
      item.withholding_tax_override = 400
      recalculate!(item)
      expect(item.withholding_tax).to eq(400)
      expect(snapshot(item)).to include("withholding" => "370.0")
      expect(described_class.explanation(snapshot(item), override: item.withholding_tax_override).last)
        .to eq("Override entered: $400.00 (method would have withheld $370.00).")
    end

    it "lets an override win when no mandatory amount applies" do
      paycheck!(Date.new(2026, 11, 6))
      item = calculate!(supplemental_run!, bonus: 250, withholding_tax_override: 10)

      expect(item.withholding_tax).to eq(10)
      expect(snapshot(item)).to include("withholding" => "55.0")
    end

    it "applies to a regular-run bonus crossing the limit and leaves the rest on the regular schedule" do
      prior_supplemental!(999_500)
      item = calculate!(run!(Date.new(2026, 11, 20)), hours_worked: 80, bonus: 1_500)

      expect(snapshot(item)).to include("classification" => "regular", "method_used" => "regular_combined",
        "mandatory_wages" => "1000.0", "method_wages" => "1700.0")
      expect(item.withholding_tax).to eq(standard_withholding(1_700) + 370.00)
    end
  end

  describe "other run types" do
    before { paycheck!(Date.new(2026, 11, 6)) }

    it "always aggregates back pay, even for a flat-rate company" do
      item = calculate!(supplemental_run!(purpose: "adjustment"), bonus: 250)

      expect(snapshot(item)).to include("requested_method" => "aggregate", "method_used" => "aggregate",
        "classification" => "supplemental")
      expect(snapshot(item).dig("method_resolution", "source")).to eq("back_pay_rule")
      expect(item.withholding_tax).to eq(30.00)
    end

    it "combines off-cycle tips with the regular paycheck as regular wages" do
      item = calculate!(supplemental_run!(purpose: "off_cycle_tips"), reported_tips: 200)

      expect(item.withholding_tax).to eq(24.00)
      expect(snapshot(item)).to include("method_used" => "tips_combined", "classification" => "regular_tips",
        "supplemental_wages" => "0.0")
    end

    it "uses the commission run's method like a bonus" do
      expect(calculate!(supplemental_run!(purpose: "commission"), bonus: 250).withholding_tax).to eq(55.00)
    end

    it "leaves a regular run with a bonus under the limit exactly as before" do
      item = calculate!(run!(Date.new(2026, 11, 20)), hours_worked: 80, bonus: 250)

      expect(item.tax_rule_snapshot).not_to have_key(described_class::SNAPSHOT_KEY)
      expect(item.withholding_tax).to eq(standard_withholding(1_450))
    end
  end

  describe "Step 4(c) and rounding" do
    before { paycheck!(Date.new(2026, 11, 6)) }

    it "drops configured Step 4(c) extra withholding on a flat-rate payment" do
      elect!(additional_withholding: 25, effective_on: Date.new(2026, 11, 7))
      item = calculate!(supplemental_run!(includes_recurring_items: true), bonus: 250)

      expect(item).to have_attributes(withholding_tax: 55.00, additional_withholding: 0)
    end

    it "rounds the flat rate half up to the cent" do
      item = calculate!(supplemental_run!, bonus: 250.25)

      expect(item.withholding_tax).to eq(55.06) # 250.25 × 22% = 55.055
    end
  end

  describe "historical recalculation" do
    def replay(item, **changes)
      copy = item.dup
      copy.assign_attributes(changes)
      copy.tax_rule_snapshot = item.tax_rule_snapshot.deep_dup
      PayrollCalculator.for(employee, copy, employment_type: "hourly", calculation_context: item.calculation_context_snapshot).calculate
      copy
    end

    it "replays the saved flat-rate method on corrected wages" do
      paycheck!(Date.new(2026, 11, 6))
      item = calculate!(supplemental_run!, bonus: 250)
      corrected = replay(item, bonus: 300)

      expect(corrected.withholding_tax).to eq(66.00)
      expect(corrected.tax_rule_snapshot.dig(described_class::SNAPSHOT_KEY, "method_used")).to eq("flat_rate")
    end

    it "replays aggregate from the saved regular paycheck even after that paycheck changes" do
      company_method!("aggregate")
      source = paycheck!(Date.new(2026, 11, 6))
      item = calculate!(supplemental_run!, bonus: 250)
      source.update_columns(fit_taxable_wages: 0)

      expect(replay(item).withholding_tax).to eq(30.00)
    end

    it "keeps a paycheck saved before these rules on its annualized withholding" do
      item = calculate!(run!(Date.new(2026, 11, 20)), bonus: 250)
      item.pay_period.update_columns(run_purpose: "bonus")
      corrected = replay(item)

      expect(corrected.withholding_tax).to eq(0)
      expect(corrected.tax_rule_snapshot).not_to have_key(described_class::SNAPSHOT_KEY)
    end
  end

  describe "review fixes" do
    def service_for(period)
      described_class.new(payroll_item: PayrollItem.new(pay_period: period), employee: employee, pay_period: period)
    end

    # A committed corrective-paycheck delta on a paycheck.
    def correction!(original, fit:, withheld:, extra: 0, snapshot: nil)
      period = create(:pay_period, company: company, cycle: "supplemental", run_purpose: "correction",
        corrects_pay_period: original.pay_period, start_date: original.pay_period.start_date,
        end_date: original.pay_period.end_date, pay_date: original.pay_period.pay_date + 4,
        status: "committed", committed_at: Time.current, includes_base_salary: false, includes_recurring_items: false)
      item = create(:payroll_item, employee: employee, pay_period: period, company: company)
      item.update_columns(correction_for_payroll_item_id: original.id, fit_taxable_wages: fit, withholding_tax: withheld,
        additional_withholding: extra, gross_pay: fit)
      item.update_columns(tax_rule_snapshot: { described_class::SNAPSHOT_KEY => snapshot }) if snapshot
      item
    end

    it "reads a corrected regular paycheck as corrected for aggregate and eligibility" do
      source = saved_paycheck!(Date.new(2026, 11, 6), fit: 300, withheld: 0)
      correction!(source, fit: 900, withheld: 60.15)
      period = supplemental_run!

      expect(service_for(period).send(:aggregate_inputs)).to include("regular_wages" => "1200.0", "regular_withheld" => "60.15")
      expect(service_for(period).send(:flat_rate_eligibility)).to include("eligible" => true)
    end

    it "doesn't count withholding a correction took back" do
      source = saved_paycheck!(Date.new(2026, 11, 6), fit: 1_200, withheld: 60.15)
      correction!(source, fit: -900, withheld: -60.15)

      expect(service_for(supplemental_run!).send(:flat_rate_eligibility)).to eq("eligible" => false)
    end

    it "counts a same-day regular run committed after the bonus run was created" do
      period = supplemental_run!(Date.new(2026, 11, 20))
      saved_paycheck!(Date.new(2026, 11, 20), fit: 1_200, withheld: 60.15)

      expect(service_for(period).send(:flat_rate_eligibility)).to include("eligible" => true, "pay_date" => "2026-11-20")
    end

    it "doesn't let Step 4(c) on a bonus-only regular paycheck make an employee eligible" do
      saved_paycheck!(Date.new(2026, 11, 6), fit: 500, withheld: 0, bonus: 500, extra: 10)

      expect(service_for(supplemental_run!).send(:flat_rate_eligibility)).to eq("eligible" => false)
    end

    it "withholds only the mandatory rate on a payment entirely over the limit, ignoring W-4 other income and Step 4(c)" do
      elect!(w4_step4a_other_income: 52_000, additional_withholding: 25, effective_on: Date.new(2026, 1, 1))
      paycheck!(Date.new(2026, 6, 5), hours: 0, bonus: 1_010_000, purpose: "bonus")
      item = calculate!(supplemental_run!(includes_recurring_items: true), bonus: 1_000)

      expect(item).to have_attributes(withholding_tax: 370.00, additional_withholding: 0)
      expect(snapshot(item)).to include("method_used" => "mandatory_only", "method_withholding" => "0.0")
      expect(snapshot(item)).not_to have_key("warning")
    end

    it "ignores parallel and practice runs as earlier aggregated payments" do
      company_method!("aggregate")
      paycheck!(Date.new(2026, 11, 6))
      calculate!(supplemental_run!(Date.new(2026, 11, 19), parallel_run: true), bonus: 5_000)
      item = calculate!(supplemental_run!, bonus: 250)

      expect(snapshot(item).dig("aggregate", "prior_payroll_item_ids")).to eq([])
      expect(item.withholding_tax).to eq(30.00)
    end

    it "keeps a rate's full precision for the calculation, the snapshot and a replay" do
      AnnualTaxConfig.for_year(2026).update_columns(supplemental_mandatory_rate: 0.396)
      paycheck!(Date.new(2026, 6, 5), hours: 0, bonus: 1_010_000, purpose: "bonus")
      item = calculate!(supplemental_run!, bonus: 1_000)

      expect(item.withholding_tax).to eq(396.00)
      expect(snapshot(item)).to include("mandatory_rate" => "0.396")
      expect(described_class.explanation(snapshot(item)).last).to start_with("Mandatory 39.6% on $1,000.00")
    end

    it "treats a missing bonus as zero" do
      expect(described_class.money(nil)).to eq(0)
      expect(described_class.money("")).to eq(0)
    end

    it "combines off-cycle tips with only the regular part of a paycheck whose bonus crossed the limit" do
      paycheck!(Date.new(2026, 6, 5), hours: 0, bonus: 999_500, purpose: "bonus")
      combined = paycheck!(Date.new(2026, 11, 6), bonus: 1_500)
      expect(SupplementalWithholding.snapshot_for(combined)).to include("method_wages" => "1700.0", "mandatory_withholding" => "370.0")
      item = calculate!(supplemental_run!(purpose: "off_cycle_tips"), reported_tips: 200)

      expect(snapshot(item).fetch("aggregate")).to include("regular_wages" => "1700.0", "regular_withheld" => "120.15")
      expect(item.withholding_tax).to eq(24.00) # $144.15 on $1,900 less $120.15
    end

    it "requires recalculating a bonus paycheck calculated before these rules" do
      paycheck!(Date.new(2026, 11, 6))
      period = supplemental_run!
      item = calculate!(period, bonus: 250)
      item.update_columns(tax_rule_snapshot: item.tax_rule_snapshot.except(described_class::SNAPSHOT_KEY))

      expect(described_class.stale_items(period).map(&:id)).to eq([ item.id ])
    end

    it "adds a corrective paycheck's differences to an earlier aggregated payment" do
      company_method!("aggregate")
      paycheck!(Date.new(2026, 11, 6))
      first = calculate!(supplemental_run!(Date.new(2026, 11, 13)), bonus: 500)
      first.pay_period.update_columns(status: "committed", committed_at: Time.current)
      correction!(first, fit: 100, withheld: 12)
      inputs = service_for(supplemental_run!).send(:aggregate_inputs)

      expect(inputs).to include("prior_payroll_item_ids" => [ first.id ],
        "prior_supplemental_wages" => "600.0", "prior_supplemental_withheld" => (first.withholding_tax + 12).to_d.to_s("F"))
    end

    it "uses rehearsal runs as regular pay in a practice copy" do
      company_method!("aggregate")
      allow_any_instance_of(Company).to receive(:practice_copy?).and_return(true)
      source = saved_paycheck!(Date.new(2026, 11, 6), fit: 1_200, withheld: 60.15, status: "calculated", parallel_run: true)

      expect(service_for(supplemental_run!).send(:aggregate_inputs)).to include("source_payroll_item_id" => source.id)
    end

    it "aggregates with the W-4 Step 2 schedule when Step 2 is checked" do
      company_method!("aggregate")
      paycheck!(Date.new(2026, 11, 6))
      elect!(w4_step2_multiple_jobs: true, effective_on: Date.new(2026, 11, 7))
      step2 = GuamTaxCalculatorV2.new(tax_year: 2026, filing_status: "single", pay_frequency: "biweekly", w4_step2_multiple_jobs: true)

      expect(calculate!(supplemental_run!, bonus: 250).withholding_tax).to eq(step2.calculate_withholding(1_450.to_d) - 60.15)
    end

    it "takes a second correction run's method from the voided correction run it copies" do
      period = supplemental_run!
      period.update_columns(status: "committed", committed_at: Time.current, correction_status: "voided", voided_at: Time.current,
        void_reason: "Synthetic void", supplemental_withholding_method: "flat_rate", supplemental_withholding_method_reason: "Original")
      first = PayPeriodCorrectionService.create_correction_run!(source_pay_period: period, actor: actor, reason: "Redo bonus")
      first.update_columns(supplemental_withholding_method: "aggregate", supplemental_withholding_method_reason: "Redo on aggregate",
        status: "committed", committed_at: Time.current, correction_status: "voided", voided_at: Time.current, void_reason: "Synthetic void")
      PayPeriodCorrectionEvent.create!(action_type: "correction_run_committed", pay_period: period, resulting_pay_period: first,
        company_id: company.id, reason: "Synthetic commit", actor_name: actor.name, financial_snapshot: {})
      period.update_columns(superseded_by_id: nil)
      second = PayPeriodCorrectionService.create_correction_run!(source_pay_period: period, actor: actor, reason: "Redo again")

      expect(second).to have_attributes(supplemental_withholding_method: "aggregate", supplemental_withholding_method_reason: "Redo on aggregate")
    end

    it "carries a voided bonus run's own method onto its correction run" do
      period = supplemental_run!
      SupplementalWithholdingOverrideService.new(pay_period: period, actor: actor).call(method: "aggregate", reason: "Dafne: aggregate")
      period.update_columns(status: "committed", committed_at: Time.current, correction_status: "voided", voided_at: Time.current,
        void_reason: "Synthetic void")
      correction_run = PayPeriodCorrectionService.create_correction_run!(source_pay_period: period, actor: actor, reason: "Redo bonus")

      expect(correction_run).to have_attributes(supplemental_withholding_method: "aggregate", supplemental_withholding_method_reason: "Dafne: aggregate")
      expect(described_class.method_resolution(correction_run)).to include("method" => "aggregate", "source" => "run")
    end

    def replay(item, **changes)
      copy = item.dup
      copy.assign_attributes(changes)
      copy.tax_rule_snapshot = item.tax_rule_snapshot.deep_dup
      PayrollCalculator.for(employee, copy, employment_type: "hourly", calculation_context: item.calculation_context_snapshot).calculate
      copy
    end

    it "replays a zero-wage bonus corrected to a positive amount by the flat rate" do
      paycheck!(Date.new(2026, 11, 6))
      item = calculate!(supplemental_run!, bonus: 0)
      expect(snapshot(item)).to include("method_used" => "zero_wages")
      corrected = replay(item, bonus: 250)

      expect(corrected.withholding_tax).to eq(55.00)
      expect(corrected.tax_rule_snapshot.dig(described_class::SNAPSHOT_KEY, "method_used")).to eq("flat_rate")
    end

    it "replays a mandatory-only regular paycheck corrected to add regular wages on the regular schedule" do
      paycheck!(Date.new(2026, 6, 5), hours: 0, bonus: 1_010_000, purpose: "bonus")
      item = calculate!(run!(Date.new(2026, 11, 20)), hours_worked: 0, bonus: 1_000)
      expect(snapshot(item)).to include("method_used" => "mandatory_only")
      corrected = replay(item, hours_worked: 80)

      expect(corrected.withholding_tax).to eq(60.15 + 370.00)
      expect(corrected.tax_rule_snapshot.dig(described_class::SNAPSHOT_KEY, "method_used")).to eq("regular_combined")
    end

    it "refuses to replay a zero-wage aggregate payment corrected to a positive amount" do
      company_method!("aggregate")
      paycheck!(Date.new(2026, 11, 6))
      item = calculate!(supplemental_run!, bonus: 0)

      expect { replay(item, bonus: 250) }.to raise_error(ArgumentError, /new supplemental run/)
    end

    it "uses the latest correction's mandatory amounts for an earlier aggregated payment" do
      company_method!("aggregate")
      paycheck!(Date.new(2026, 11, 6))
      first = calculate!(supplemental_run!(Date.new(2026, 11, 13)), bonus: 15_000)
      first.pay_period.update_columns(status: "committed", committed_at: Time.current)
      first.update_columns(withholding_tax: 4_291.94, tax_rule_snapshot: first.tax_rule_snapshot.merge(
        described_class::SNAPSHOT_KEY => snapshot(first).merge("mandatory_wages" => "5000.0", "mandatory_withholding" => "1850.0")))
      correction!(first, fit: -7_000, withheld: -2_511.78,
        snapshot: snapshot(first).merge("mandatory_wages" => "0.0", "mandatory_withholding" => "0.0"))
      inputs = service_for(supplemental_run!).send(:aggregate_inputs)

      expect(inputs).to include("prior_supplemental_wages" => "8000.0", "prior_supplemental_withheld" => "1780.16")
    end

    it "ignores an intake bonus amount the operator removed" do
      item = saved_paycheck!(Date.new(2026, 11, 6), fit: 900, withheld: 28.08)
      item.update_columns(imported_bonus: 600)

      expect(service_for(supplemental_run!).send(:flat_rate_eligibility)).to include("eligible" => true, "basis" => "regular_withholding")
    end

    it "counts a regular-run bonus toward $1M only up to the paycheck's withholdable wages" do
      saved_paycheck!(Date.new(2026, 6, 5), fit: 15_000, withheld: 0, bonus: 20_000)

      expect(service_for(supplemental_run!).send(:ytd_supplemental_before)).to eq(15_000)
    end

    it "doesn't flag a regular-run bonus with no withholdable wages over the limit" do
      saved_paycheck!(Date.new(2026, 6, 5), fit: 1_010_000, withheld: 0, purpose: "bonus",
        start_date: Date.new(2026, 6, 1), end_date: Date.new(2026, 6, 4))
      regular = run!(Date.new(2026, 11, 20))
      create(:payroll_item, employee: employee, pay_period: regular, company: company)
        .update_columns(bonus: 500, fit_taxable_wages: 0, tax_rule_snapshot: { "engine" => "annual_tax_config_v2" })

      expect(described_class.stale_items(regular)).to be_empty
    end

    it "blocks approval when an override takes a payment taxed on its own to $0" do
      company_method!("aggregate")
      period = supplemental_run!(Date.new(2026, 1, 9))
      item = calculate!(period, bonus: 10_000)
      expect(described_class.standalone_items(period)).to be_empty

      item.withholding_tax_override = 0
      recalculate!(item)
      expect(described_class.standalone_items(period).map(&:id)).to eq([ item.id ])
    end

    it "doesn't block a payment taxed on its own whose only withholding is the mandatory part" do
      company_method!("aggregate")
      paycheck!(Date.new(2026, 1, 2), hours: 0, bonus: 999_900, purpose: "bonus")
      period = supplemental_run!(Date.new(2026, 1, 9))
      item = calculate!(period, bonus: 250)

      expect(snapshot(item)).to include("method_used" => "standalone", "method_withholding" => "0.0", "mandatory_withholding" => "55.5")
      expect(snapshot(item)).not_to have_key("warning")
      expect(described_class.standalone_items(period)).to be_empty
    end

    it "requires recalculating a paycheck calculated under a method the run no longer uses" do
      paycheck!(Date.new(2026, 11, 6))
      period = supplemental_run!
      calculate!(period, bonus: 250)
      expect(described_class.stale_items(period)).to be_empty

      period.update_columns(supplemental_withholding_method: "aggregate", supplemental_withholding_method_reason: "Changed")
      expect(described_class.stale_items(period).map(&:employee_id)).to eq([ employee.id ])
    end

    it "caps a corrected regular-run bonus at the corrected withholdable wages" do
      original = saved_paycheck!(Date.new(2026, 6, 5), fit: 15_000, withheld: 0, bonus: 20_000)
      correction!(original, fit: 1_000, withheld: 0)

      expect(service_for(supplemental_run!).send(:ytd_supplemental_before)).to eq(16_000)
    end

    it "counts a committed same-day aggregated payment created after this run, but never two that count each other" do
      company_method!("aggregate")
      paycheck!(Date.new(2026, 11, 6))
      earlier_created = supplemental_run!
      item = create(:payroll_item, employee: employee, pay_period: earlier_created, company: company, hours_worked: 0, pay_rate: 15, bonus: 500)
      later_created = supplemental_run!
      committed = calculate!(later_created, bonus: 250)
      later_created.update_columns(status: "committed", committed_at: Time.current)
      expect(committed.withholding_tax).to eq(30.00)

      recalculate!(item)
      expect(snapshot(item).dig("aggregate", "prior_payroll_item_ids")).to eq([ committed.id ])
      expect(item.withholding_tax).to eq(60.00)

      # Recalculating the later-created payment (reopened, not committed):
      # the earlier-created one now qualifies by creation order alone, but it
      # already counted this payment, so it doesn't count back.
      later_created.update_columns(status: "calculated", committed_at: nil)
      earlier_created.update_columns(status: "calculated")
      inputs = described_class.new(payroll_item: committed, employee: employee, pay_period: later_created,
        tax_calculator: GuamTaxCalculatorV2.new(tax_year: 2026, filing_status: "single", pay_frequency: "biweekly"))
        .send(:aggregate_inputs)
      expect(inputs).to include("prior_payroll_item_ids" => [])
      expect(snapshot(item).dig("aggregate", "prior_payroll_item_ids")).to include(committed.id)
    end

    it "labels a corrective paycheck's method lines as the corrected paycheck in full" do
      paycheck!(Date.new(2026, 11, 6))
      original = calculate!(supplemental_run!, bonus: 250)
      original.pay_period.update_columns(status: "committed", committed_at: Time.current)
      delta = correction!(original, fit: 50, withheld: 11, snapshot: snapshot(original).merge("method_wages" => "300.0",
        "method_withholding" => "66.0", "withholding" => "66.0"))
      json = Api::V1::Admin::PayPeriodsController.new.send(:supplemental_withholding_item_json, delta.reload)

      expect(json).to include(correction_entry: true)
      expect(json.fetch(:lines).first).to eq("Corrected paycheck in full (this correction withholds the difference, $11.00):")
    end

    it "requires recalculating a regular run whose bonus now crosses the limit" do
      regular = run!(Date.new(2026, 11, 20))
      calculate!(regular, hours_worked: 80, bonus: 1_500)
      expect(described_class.stale_items(regular)).to be_empty

      paycheck!(Date.new(2026, 6, 5), hours: 0, bonus: 999_000, purpose: "bonus")
      expect(described_class.stale_items(regular).map(&:employee_id)).to eq([ employee.id ])
    end
  end

  describe "method settings" do
    let(:period) { supplemental_run! }

    def firm_default!(method)
      OrganizationConfigDefault.create!(organization: organization, effective_on: Date.new(2026, 1, 1), version: 1,
        options: { described_class::SETTING_KEY => method }, reason: "Synthetic firm default", allow_historical_effective_on: true)
    end

    def unpinned_profile!(options = {}, explicit: [])
      base = ClientOperatingProfiles::LegacyProfileBuilder.attributes_for(company, effective_on: Date.new(2026, 1, 1))
      ClientOperatingProfile.create!(base.merge(version: 1, legacy_pinned: false, explicit_override_keys: explicit,
        options: base.fetch(:options).deep_merge(options)))
    end

    it "resolves run, then company, then firm, then platform, with provenance" do
      expect(described_class.method_resolution(period)).to include("method" => "flat_rate", "source" => "platform")

      firm_default!("aggregate")
      unpinned_profile!
      expect(described_class.method_resolution(period)).to include("method" => "aggregate", "source" => "firm",
        "source_label" => "Firm default", "since" => "2026-01-01")

      ClientOperatingProfile.where(company: company).delete_all
      unpinned_profile!({ "withholding" => { "supplemental_method" => "flat_rate" } }, explicit: [ described_class::SETTING_KEY ])
      expect(described_class.method_resolution(period)).to include("method" => "flat_rate", "source" => "client")

      SupplementalWithholdingOverrideService.new(pay_period: period, actor: actor).call(method: "aggregate", reason: "Year-end bonus on aggregate")
      expect(described_class.method_resolution(period.reload)).to include("method" => "aggregate", "source" => "run",
        "reason" => "Year-end bonus on aggregate", "set_by" => actor.name)
    end

    it "refuses a firm-default change that would alter a calculated bonus run, and allows it for drafts" do
      unpinned_profile!
      paycheck!(Date.new(2026, 11, 6))
      period = supplemental_run!
      calculate!(period, bonus: 250)
      create(:company_assignment, user: actor, company: company)
      change = lambda do
        OrganizationConfigDefaults::UpdateService.new(organization: organization, actor: actor,
          effective_on: Date.new(2026, 11, 10).iso8601, options: { described_class::SETTING_KEY => "aggregate" },
          reason: "Synthetic change", expected_version: nil).call
      end
      travel_to(Time.find_zone("Pacific/Guam").local(2026, 11, 10, 9)) do
        period.update_columns(status: "calculated")
        expect { change.call }.to raise_error(OrganizationConfigDefaults::UpdateService::Blocked)

        period.update_columns(status: "draft")
        expect { change.call }.not_to raise_error
      end
    end

    it "makes the setting a validated, pay-calculation firm default" do
      expect(PlatformConfigCatalog.pay_calc?(described_class::SETTING_KEY)).to be(true)
      expect(PlatformConfigCatalog.validation_errors(described_class::SETTING_KEY => "aggregate")).to be_empty
      expect(PlatformConfigCatalog.validation_errors(described_class::SETTING_KEY => "percentage")).not_to be_empty
    end
  end

  describe "run override" do
    let(:period) { supplemental_run! }
    let(:service) { SupplementalWithholdingOverrideService.new(pay_period: period, actor: actor) }

    it "requires a reason and writes an audit entry" do
      expect { service.call(method: "aggregate", reason: " ") }.to raise_error(SupplementalWithholdingOverrideService::Error, /reason/)

      expect { service.call(method: "aggregate", reason: "Dafne asked for aggregate") }.to change(AuditLog, :count).by(1)
      log = AuditLog.where(action: SupplementalWithholdingOverrideService::AUDIT_ACTION).last
      expect(log.metadata).to include("reason" => "Dafne asked for aggregate",
        "before_values" => { "supplemental_withholding_method" => nil },
        "after_values" => { "supplemental_withholding_method" => "aggregate" })
      expect(period.reload).to have_attributes(supplemental_withholding_method: "aggregate",
        supplemental_withholding_method_set_by_id: actor.id)

      service.call(method: nil, reason: "Back to the company setting")
      expect(period.reload).to have_attributes(supplemental_withholding_method: nil, supplemental_withholding_method_reason: nil)
    end

    it "returns a calculated run to draft and is refused once approved" do
      paycheck!(Date.new(2026, 11, 6))
      item = calculate!(period, bonus: 250)
      period.update_columns(status: "calculated", calculated_at: Time.current)

      service.call(method: "aggregate", reason: "Closer to actual")
      expect(period.reload).to have_attributes(status: "draft")
      expect(recalculate!(item.reload).withholding_tax).to eq(30.00)

      period.update_columns(status: "approved")
      expect { service.call(method: "flat_rate", reason: "Change") }
        .to raise_error(SupplementalWithholdingOverrideService::Error, /before approval/)
      expect(period.reload.update(supplemental_withholding_method: "flat_rate", supplemental_withholding_method_reason: "x")).to be(false)
    end

    it "is refused on a run that isn't bonus or commission" do
      back_pay = supplemental_run!(purpose: "adjustment")
      expect { SupplementalWithholdingOverrideService.new(pay_period: back_pay, actor: actor).call(method: "flat_rate", reason: "x") }
        .to raise_error(SupplementalWithholdingOverrideService::Error, /bonus and commission/)
    end
  end

  describe "approval checks" do
    def validate!(period)
      PayPeriodLifecycleService.new(pay_period: period, actor: actor).send(:validate_supplemental_withholding!)
    end

    it "requires recalculation when the aggregated regular paycheck changes" do
      company_method!("aggregate")
      source = paycheck!(Date.new(2026, 11, 6))
      period = supplemental_run!
      calculate!(period, bonus: 250)
      expect { validate!(period) }.not_to raise_error

      source.update_columns(fit_taxable_wages: 1_300)
      expect { validate!(period) }.to raise_error(PayPeriodLifecycleService::InvalidTransitionError, /Recalculate payroll/)
    end

    it "requires recalculation when an earlier supplemental run commits and moves the $1M total" do
      paycheck!(Date.new(2026, 11, 6))
      period = supplemental_run!
      calculate!(period, bonus: 250)
      paycheck!(Date.new(2026, 6, 5), hours: 0, bonus: 1_000_000, purpose: "bonus")

      expect { validate!(period) }.to raise_error(PayPeriodLifecycleService::InvalidTransitionError, /Recalculate payroll/)
    end

    it "blocks a standalone payment until its warning is reviewed" do
      company_method!("aggregate")
      period = supplemental_run!(Date.new(2026, 1, 9))
      calculate!(period, bonus: 250)
      expect { validate!(period) }.to raise_error(PayPeriodLifecycleService::InvalidTransitionError, /withholds \$0\.00 income tax/)

      warning = PayrollWageWarnings.new(period).warnings.find { |entry| entry.fetch(:code) == PayrollWageWarnings::SUPPLEMENTAL_STANDALONE }
      AuditLog.record!(user: actor, company_id: company.id, action: PayrollWageWarnings::REVIEW_ACTION, record_type: "pay_periods",
        record_id: period.id, metadata: { warning_key: warning.fetch(:key), warning_code: warning.fetch(:code), reason: "First bonus, $0 is right" })
      expect { validate!(period) }.not_to raise_error
    end
  end

  describe "Guam territorial income tax" do
    it "takes the rates from the verified annual tax configuration and clears verification when one changes" do
      config = AnnualTaxConfig.for_year(2026)
      expect(config).to have_attributes(supplemental_flat_rate: 0.22, supplemental_mandatory_rate: 0.37,
        supplemental_mandatory_threshold: 1_000_000)
      paycheck!(Date.new(2026, 11, 6))
      item = calculate!(supplemental_run!, bonus: 250)
      expect(snapshot(item)).to include("annual_tax_config_id" => config.id, "mandatory_rate" => "0.37",
        "mandatory_threshold" => "1000000.0")
      expect(item.tax_rule_snapshot["engine"]).to eq("annual_tax_config_v2")

      config.update!(supplemental_flat_rate: 0.25)
      expect(config.reload.verification_status).to eq("draft")
    end

    it "names who confirmed the Guam treatment, or that it awaits confirmation" do
      expect(described_class.guam_confirmation_note).to include("confirmed" => false)
      stub_const("#{described_class}::GUAM_CONFIRMATION",
        { "confirmed_by" => "Dafne", "confirmed_on" => "2026-12-15", "reference" => "DRT email" })
      expect(described_class.guam_confirmation_note.fetch("message"))
        .to eq("Guam treatment of supplemental withholding confirmed with DRT by Dafne on 2026-12-15 (DRT email).")
    end
  end
end
