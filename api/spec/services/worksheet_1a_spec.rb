# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Worksheet 1A for 2027 and later" do
  include HistoricalYtdBridgeFixtureHelper

  let(:projection) { Rails.root.join("spec/fixtures/worksheet_1a/projected_2027.json").read }
  let(:source_pdf) { "%PDF-1.7\nSynthetic IRS publication evidence for import tests only\n" }
  let(:manifest) do
    # Simulate a future reviewed release in memory. The checked-in projections
    # identify themselves as projections and fail the production import gate.
    JSON.parse(projection).merge("source" => {
      "status" => "final", "tax_year" => 2027, "revision" => "Synthetic 2027 test publication", "url" => Worksheet1a.archived_url(2027),
      "sha256" => Digest::SHA256.hexdigest(source_pdf), "pages" => [ 10, 12 ]
    })
  end
  let(:actor) { create(:user, role: "admin") }
  let(:operator) { create(:user, role: "accountant") }

  def importer_for(data = manifest, **options)
    Worksheet1aImport.new(data.to_json, source_pdf: source_pdf, **options)
  end

  def apply(importer = importer_for, imported_by: operator.id, **options)
    importer.apply!(approved_manifest_sha256: importer.dry_run.fetch(:manifest_sha256), imported_by:, **options)
  end

  def simulate_year_activation(year = 2027)
    allow(AnnualTaxConfig).to receive(:supported_withholding_year?).and_call_original
    allow(AnnualTaxConfig).to receive(:supported_withholding_year?).with(year).and_return(true)
  end

  def verify(config)
    config.verify!(actor: actor, source_note: "Synthetic reviewer decision for exact fixture", reviewed_digest: config.review_digest)
    config.reload
  end

  def calculator(tax_year: 2027, filing_status: "single", pay_frequency: "monthly", **options)
    GuamTaxCalculatorV2.new(tax_year:, filing_status:, pay_frequency:, **options)
  end

  it "dry-runs all 48 rows, pins the manifest and source hashes, and preserves every exact input on import" do
    importer = importer_for
    report = importer.dry_run
    expect(AnnualTaxConfig.for_year(2027)).to be_nil
    expect(report).to include(tax_year: 2027, action: "create", manifest_sha256: Digest::SHA256.hexdigest(manifest.to_json),
      source_sha256: Digest::SHA256.hexdigest(source_pdf), source_pdf_matched: true)
    expect(report.fetch(:row_counts).values).to eq(Array.new(3, { "standard" => 8, "step2" => 8 }))

    config = apply(importer, imported_by: operator.email.upcase)
    expect(config).to be_final_worksheet_1a
    expect(config).not_to be_verified
    expect(AnnualTaxConfig.supported_withholding_year?(2027)).to be(false)
    expect { verify(config) }.to raise_error(AnnualTaxConfig::UnverifiedTaxYearError)

    config.worksheet_dataset.fetch("filings").each do |filing|
      fixture = manifest.fetch("filings").find { |inputs| inputs.fetch("filing_status") == filing.fetch("filing_status") }
      expect(filing.fetch("standard_deduction").to_d).to eq(fixture.fetch("standard_deduction").to_d)
      fixture.fetch("schedules").each do |schedule, rows|
        stored = filing.fetch("schedules").fetch(schedule)
        expect(stored.map { |row| row.transform_values { |value| value.is_a?(String) ? value.to_d : value } }).to eq(
          rows.map { |row| row.transform_values { |value| value.is_a?(String) ? value.to_d : value } }
        )
      end
    end

    expect(config.withholding_source.fetch("dataset_sha256")).to eq(report.fetch(:dataset_sha256))
    expect(config.withholding_source.fetch("imported_by")).to eq(operator.id)
    expect(config.audit_logs.last).to have_attributes(user_id: operator.id, field_name: "worksheet_1a_manifest")
    expect(importer.dry_run.fetch(:action)).to eq("unchanged")
    expect { apply(importer, imported_by: actor.id) }.not_to change { [ config.reload.updated_at, TaxBracket.count, config.audit_logs.count ] }
  end

  it "populates the matching FICA-only draft and makes verified reruns harmless" do
    load Rails.root.join("db/seeds/tax_config_2027_draft.rb")
    importer = importer_for
    expect(importer.dry_run.fetch(:action)).to eq("populate")
    config = apply(importer)
    simulate_year_activation
    verify(config)

    expect { apply(importer) }.not_to change { [ config.reload.verified_at, config.review_digest, config.audit_logs.count ] }
    expect(config).to be_verified
  end

  it "rejects stale or unapproved replacement and resets verification on an explicitly reviewed replacement" do
    config = apply
    simulate_year_activation
    verify(config)
    data = manifest.deep_dup
    data["source"]["revision"] = "Synthetic corrected 2027 revision"
    data["filings"].first["schedules"]["step2"][2]["base_tax"] = "640.01"
    replacement = importer_for(data)
    original_digest = config.review_digest

    expect(replacement.dry_run).to include(action: "replace", current_review_digest: original_digest, current_status: "verified")
    expect { apply(replacement) }.to raise_error(ArgumentError, /requires the current review digest/)
    expect { apply(replacement, replace_review_digest: "stale", replacement_approval: "Synthetic approval") }.to raise_error(ArgumentError)
    approval = { replace_review_digest: original_digest, replacement_approval: "Synthetic approval" }
    expect { apply(replacement, **approval) }.to raise_error(ArgumentError, /REPLACEMENT_APPROVED_BY/)
    expect { apply(replacement, **approval, replacement_approved_by: operator.email) }.to raise_error(ArgumentError, /differ from the importer/)
    expect(config.reload.review_digest).to eq(original_digest)

    updated = apply(replacement, **approval, replacement_approved_by: actor.email)
    expect(updated.review_digest).not_to eq(original_digest)
    expect(updated).to be_final_worksheet_1a
    expect(updated).not_to be_verified
    expect(updated.verified_at).to be_nil
    expect(updated.withholding_source).to include("imported_by" => operator.id, "replacement_approved_by" => actor.id)
    expect(updated.audit_logs.last).to have_attributes(user_id: operator.id, new_value: a_string_including(actor.id.to_s, "Synthetic approval"))
    expect { updated.verify!(actor:, source_note: "Synthetic review", reviewed_digest: original_digest) }.to raise_error(AnnualTaxConfig::StaleReviewError)
  end

  it "requires a real active staff operator before applying the manifest" do
    [ nil, "unknown@example.com", create(:user, role: "client").id, create(:user, active: false).id ].each do |identifier|
      expect { apply(imported_by: identifier) }.to raise_error(ArgumentError, /IMPORTED_BY must identify an active staff user/)
    end
    expect(AnnualTaxConfig.for_year(2027)).to be_nil
  end

  it "rejects the official 2026 standard bands without relying on a 2026 database record" do
    manifest.fetch("filings").each do |filing|
      bands = AnnualTaxConfig::OFFICIAL_2026_WITHHOLDING.fetch(filing.fetch("filing_status")).fetch(:standard)
      filing.fetch("schedules")["standard"] = bands.map.with_index(1) do |(minimum, maximum, rate), order|
        { "order" => order, "min_income" => minimum.to_s, "max_income" => maximum&.to_s,
          "rate" => rate.to_s, "excess_threshold" => minimum.to_s, "base_tax" => "0" }
      end
    end
    expect(AnnualTaxConfig.for_year(2026)).to be_nil
    expect { importer_for.dry_run }.to raise_error(ArgumentError, /match 2026/)
    expect {
      importer_for.apply!(approved_manifest_sha256: Digest::SHA256.hexdigest(manifest.to_json), imported_by: operator.id)
    }.to raise_error(ArgumentError, /match 2026/)

    override = importer_for(allow_unchanged_standard_schedules: true)
    expect(override.dry_run.fetch(:warnings)).to include("Standard schedules match 2026 (override enabled)")
    expect(apply(override).withholding_source.fetch("unchanged_standard_schedules_from")).to eq(2026)
  end

  it "compares standard bands against the latest previously verified year, even across a gap" do
    config = apply
    simulate_year_activation
    verify(config)
    later = manifest.deep_dup
    later["tax_year"] = later["source"]["tax_year"] = 2029
    later["source"].merge!("revision" => "Synthetic 2029 test publication", "url" => Worksheet1a.archived_url(2029))

    expect { importer_for(later).dry_run }.to raise_error(ArgumentError, /match 2027/)
    override = importer_for(later, allow_unchanged_standard_schedules: true)
    expect(apply(override).withholding_source.fetch("unchanged_standard_schedules_from")).to eq(2027)
  end

  it "warns about mismatched published columns and accepts the reviewed exact values" do
    manifest["source"]["url"] = "https://www.irs.gov/pub/irs-pdf/p15t.pdf"
    row = manifest.fetch("filings").find { |filing| filing["filing_status"] == "single" }.dig("schedules", "standard", 2)
    row.merge!("base_tax" => "1281.01", "excess_threshold" => "20799.99")
    step2 = manifest.fetch("filings").find { |filing| filing["filing_status"] == "single" }.dig("schedules", "step2", 2)
    step2["excess_threshold"] = (step2.fetch("min_income").to_d + "0.01".to_d).to_s("F")
    importer = importer_for

    expect(importer.dry_run.fetch(:warnings)).to include(
      a_string_including(Worksheet1a.archived_url(2027)),
      "single standard row 3: excess threshold differs from the lower bound",
      "single step2 row 3: excess threshold differs from the lower bound",
      'single standard row 3: base tax differs from the cumulative sum by more than $1'
    )
    expect(apply(importer)).to be_final_worksheet_1a
  end

  it "rejects illustrative sources, source mismatches, invalid decimal precision and malformed bands" do
    expect { Worksheet1aImport.new(projection) }.to raise_error(ArgumentError, /final IRS/)
    expect { importer_for(manifest.merge("tax_year" => 2028)) }.to raise_error(ArgumentError, /final IRS/)
    expect { importer_for(manifest.deep_merge("source" => { "revision" => "2026 tables" })) }.to raise_error(ArgumentError, /final IRS/)
    expect { Worksheet1aImport.new(manifest.to_json, source_pdf: "different document") }.to raise_error(ArgumentError, /PDF SHA-256/)
    expect { importer_for.apply!(approved_manifest_sha256: "other manifest") }.to raise_error(ArgumentError, /reviewed manifest SHA-256/)
    expect { Worksheet1aImport.new(manifest.to_json).apply!(approved_manifest_sha256: Digest::SHA256.hexdigest(manifest.to_json)) }.to raise_error(ArgumentError, /matching source PDF/)

    row = manifest.fetch("filings").first.fetch("schedules").fetch("step2").last
    row["base_tax"] = "99618.881"
    expect { importer_for }.to raise_error(ArgumentError, /exact nonnegative decimal/)
    row["base_tax"] = "99618.88"
    row["max_income"] = "1000000"
    expect { importer_for }.to raise_error(ArgumentError, /incomplete Worksheet 1A/)
  end

  it "clones both schedules without carrying the prior year's source or approval" do
    config = apply
    copy = AnnualTaxConfig.create_from_previous(2028, source_year: 2027)
    expect(copy.worksheet_dataset).to eq(config.worksheet_dataset.merge("tax_year" => 2028))
    expect(copy.withholding_source).to be_nil
    expect(copy).not_to be_verified
    expect(copy.config_for("single").step2_tax_brackets.first.schedule_order).to eq(1)
    expect { copy.destroy! }.to change(TaxBracket, :count).by(-48)
  end

  it "fails verification and live lookup with missing Step 2 even after the supported-year switch" do
    config = apply
    simulate_year_activation
    config.config_for("married").step2_tax_brackets.destroy_all

    expect { verify(config) }.to raise_error(ArgumentError, /standard and Step 2/)
    config.update_columns(verification_status: "verified", verified_at: Time.current, verified_by: "invalid manual toggle")
    expect(AnnualTaxConfig.verified_for_year?(2027)).to be(false)
    expect(TaxYearReadiness.new(today: Date.new(2027, 1, 1)).as_json.fetch(:verified_years)).not_to include(2027)
    expect { calculator }.to raise_error(AnnualTaxConfig::UnverifiedTaxYearError)
  end

  it "detects rule tampering in any schedule and replays a frozen snapshot independently" do
    config = apply
    simulate_year_activation
    verify(config)
    live = calculator(w4_step2_multiple_jobs: true)
    snapshot = JSON.parse(live.rule_snapshot.to_json)
    before_edit = live.calculate(gross_pay: 11_714.42.to_d)

    invalid = snapshot.deep_dup
    invalid["worksheet_inputs"]["filings"].first["schedules"]["step2"][2]["base_tax"] = "640.01"
    expect { calculator(rule_snapshot: invalid) }.to raise_error(ArgumentError, /schedule or digest mismatch/)
    expect { calculator(rule_snapshot: snapshot.merge("withholding_method" => "legacy_progressive")) }.to raise_error(ArgumentError, /method mismatch/)
    expect { calculator(rule_snapshot: snapshot.merge("medicare_rate" => "0.02")) }.to raise_error(ArgumentError, /schedule or digest mismatch/)

    config.config_for("head_of_household").step2_tax_brackets.update_all(base_tax: 1)
    expect { live.calculate(gross_pay: 11_714.42.to_d) }.to raise_error(AnnualTaxConfig::UnverifiedTaxYearError)
    expect { verify(config) }.to raise_error(ArgumentError, /final Worksheet 1A manifest/)

    config.update!(ss_wage_base: 1)
    replay = calculator(w4_step2_multiple_jobs: true, rule_snapshot: snapshot)
    expect(replay.calculate(gross_pay: 11_714.42.to_d)).to eq(before_edit)
    expect(replay.rule_snapshot).to eq(snapshot)
  end

  it "matches 30 independent golden cases and both Single/MFS aliases" do
    config = apply
    simulate_year_activation
    verify(config)
    vectors = JSON.parse(Rails.root.join("spec/fixtures/worksheet_1a/projected_2027_golden.json").read)
    vectors.each do |vector|
      status = vector.fetch("filing_status")
      aliases = status == "single" ? [ status, "married_separate", "single_or_married_filing_separately" ] : [ status ]
      aliases.each do |filing_status|
        expect(Worksheet1a).to receive(:tentative_annual_tax).with(vector.fetch("adjusted").to_d, anything).and_wrap_original do |method, adjusted, rows|
          amount = method.call(adjusted, rows)
          expect(amount.round(2, BigDecimal::ROUND_HALF_UP)).to eq(vector.fetch("tentative_display").to_d)
          amount
        end
        calc = calculator(filing_status:, pay_frequency: GuamTaxCalculatorV2::PAY_FREQUENCIES.key(vector.fetch("periods")),
          w4_step2_multiple_jobs: vector.fetch("checked"), w4_step4a_other_income: vector.fetch("other_income").to_d,
          w4_step4b_deductions: vector.fetch("deductions").to_d)
        actual = calc.calculate_withholding(vector.fetch("wages").to_d, w4_dependent_credit: vector.fetch("credit").to_d)
        expect(actual + vector.fetch("extra").to_d).to eq(vector.fetch("withholding").to_d), "golden case #{vector.fetch('case')} (#{filing_status})"
      end
    end
  end

  it "uses the independently transcribed Single base tax at the $20,800 boundary" do
    config = apply
    simulate_year_activation
    verify(config)
    rows = calculator.rule_snapshot.dig("worksheet_inputs", "filings", 0, "schedules", "standard")
    { "20799.99" => "1279.999", "20800.00" => "1280", "20800.01" => "1280.0012" }.each do |wages, tax|
      expect(Worksheet1a.tentative_annual_tax(wages.to_d, rows)).to eq(tax.to_d)
    end
  end

  it "covers zero wages and $1 million of adjusted wages for each filing status" do
    config = apply
    simulate_year_activation
    verify(config)
    # Independent annual top-band totals for standard and Step 2(c), respectively.
    {
      "single" => %w[321569.00 344193.32],
      "married" => %w[282129.00 323678.00],
      "head_of_household" => %w[316620.25 341718.94]
    }.each do |status, expected|
      [ false, true ].zip(expected).each do |checked, annual_tax|
        calc = calculator(filing_status: status, w4_step2_multiple_jobs: checked, pay_frequency: "semimonthly")
        expect(calc.calculate_withholding(0.to_d)).to eq(0)
        adjustment = checked ? 0 : (status == "married" ? 12_900 : 8_600)
        # Supply the difference on Step 4(a) so the annualized amount is exact.
        other_income = 1_000_000 + adjustment - 41_666 * 24
        top = calculator(filing_status: status, w4_step2_multiple_jobs: checked, pay_frequency: "semimonthly",
          w4_step4a_other_income: other_income)
        expect(top.calculate_withholding(41_666)).to eq((annual_tax.to_r * 100 / 24).round.to_d / 100)
      end
    end
  end

  it "matches tentative tax one cent below, at and above every band and each frequency in both schedules" do
    config = apply
    simulate_year_activation
    verify(config)
    manifest.fetch("filings").each do |filing|
      filing.fetch("schedules").each do |schedule, rows|
        checked = schedule == "step2"
        adjustment = checked ? 0.to_d : filing.fetch("standard_deduction").to_d
        calc = calculator(filing_status: filing.fetch("filing_status"), w4_step2_multiple_jobs: checked)
        stored = calc.rule_snapshot.dig("worksheet_inputs", "filings", 0, "schedules", schedule)
        rows.each_with_index do |row, index|
          [ "-0.01", "0", "0.01" ].each do |delta|
            adjusted = row.fetch("min_income").to_d + delta.to_d
            next if adjusted.negative?

            band = delta.start_with?("-") ? rows.fetch(index - 1) : row
            expected = band.fetch("base_tax").to_d + band.fetch("rate").to_d * (adjusted - band.fetch("excess_threshold").to_d)
            expect(Worksheet1a.tentative_annual_tax(adjusted, stored)).to eq(expected)
          end
        end

        GuamTaxCalculatorV2::PAY_FREQUENCIES.each do |frequency, periods|
          wages = "1932.44".to_d
          adjusted = wages * periods - adjustment
          row = rows.reverse.find { |band| band.fetch("min_income").to_d <= adjusted }
          expected_cents = ((row.fetch("base_tax").to_r + row.fetch("rate").to_r * (adjusted.to_r - row.fetch("excess_threshold").to_r)) * 100 / periods).round
          engine = calculator(filing_status: filing.fetch("filing_status"), pay_frequency: frequency, w4_step2_multiple_jobs: checked)
          expect(engine.calculate_withholding(wages)).to eq(expected_cents.to_d / 100)
        end
      end
    end
  end

  it "uses the stored excess threshold and applies the same method to a later year" do
    manifest["tax_year"] = manifest["source"]["tax_year"] = 2028
    manifest["source"].merge!("revision" => "Synthetic 2028 test publication", "url" => Worksheet1a.archived_url(2028))
    manifest["fica"]["additional_medicare_threshold"] = "200010"
    row = manifest.fetch("filings").find { |filing| filing["filing_status"] == "single" }.fetch("schedules").fetch("step2").fetch(2)
    row["excess_threshold"] = "14500"
    config = apply
    simulate_year_activation(2028)
    verify(config)
    calc = calculator(tax_year: 2028, w4_step2_multiple_jobs: true)
    # 640 + 0.12 × (15,000 - 14,500), divided by 12.
    expect(calc.calculate(gross_pay: 1250).fetch(:withholding)).to eq(58.33.to_d)
    context = EmployeeYearFicaContext.new(employee: create(:employee), year: 2028)
    expect(context.increment(wages_delta: 200_020, tips_delta: 0, rules: calc.rule_snapshot)).to include(
      additional_medicare_taxable_wages: 10, additional_medicare_tax: 0.09.to_d
    )

    employee = create(:employee)
    apply_historical_ytd_balance(company: employee.company, employee:, through_pay_date: Date.new(2028, 6, 30),
      gross_pay: 200_005, medicare_taxable_wages: 200_005, social_security_taxable_wages: 192_300)
    opening_context = EmployeeYearFicaContext.new(employee:, year: 2028)
    expect(opening_context.increment(wages_delta: 4, tips_delta: 0, rules: calc.rule_snapshot)).to include(
      additional_medicare_taxable_wages: 0, additional_medicare_tax: 0
    )
    expect(opening_context.increment(wages_delta: 15, tips_delta: 0, rules: calc.rule_snapshot)).to include(
      additional_medicare_taxable_wages: 10, additional_medicare_tax: 0.09.to_d
    )
  end

  describe "pre-tax 401(k) withholding on a paycheck" do
    let(:company) { create(:company) }
    let(:period) do
      create(:pay_period, company:, start_date: Date.new(2027, 1, 1),
        end_date: Date.new(2027, 1, 15), pay_date: Date.new(2027, 1, 19))
    end

    before do
      config = apply
      simulate_year_activation
      verify(config)
      AnnualRetirementLimit.create!(tax_year: 2027, elective_deferral_limit: 25_500, catch_up_limit: 8_500,
        enhanced_catch_up_limit: 11_750, roth_catch_up_wage_threshold: 155_000, annual_additions_limit: 75_000,
        compensation_limit: 375_000, source_name: "Synthetic test limits", source_url: "https://www.irs.gov/pub/irs-drop/n-26-66.pdf")
    end

    def paycheck(type:, frequency:, gross:, contribution:, credit: 0)
      employee = create(:employee, type, company:, pay_rate: gross, pay_frequency: frequency,
        **(type == :salary ? { salary_type: "per_period" } : {}))
      if credit.positive?
        employee.employee_w4_elections.create!(
          **EmployeeW4Election::DEFAULT_PROFILE_ATTRIBUTES.except(:w4_effective_on).merge(w4_dependent_credit: credit),
          company:, effective_on: period.start_date, source: "staff", reason: "Synthetic signed W-4"
        )
      end
      employee.employee_retirement_elections.create!(company:, effective_on: period.start_date, participating: true,
        traditional_contribution_type: "fixed", traditional_amount: contribution,
        plan_source_reference: "Synthetic signed plan", source: "staff", reason: "Synthetic signed election")
      item = create(:payroll_item, company:, employee:, pay_period: period, employment_type: type.to_s,
        hours_worked: type == :hourly ? 1 : 0, pay_rate: gross)
      item.calculate!
      item.reload
    end

    %i[hourly salary].each do |type|
      it "rounds the monthly and semimonthly half-cent cases for a #{type} employee" do
        monthly = paycheck(type:, frequency: "monthly", gross: "2048.18", contribution: "48.13", credit: 500)
        expect(monthly).to have_attributes(gross_pay: "2048.18".to_d, retirement_payment: "48.13".to_d, withholding_tax: "20.01".to_d)
        semimonthly = paycheck(type:, frequency: "semimonthly", gross: "8192.05", contribution: "100.05")
        expect(semimonthly).to have_attributes(gross_pay: "8192.05".to_d, retirement_payment: "100.05".to_d, withholding_tax: "1457.71".to_d)
      end

      it "matches the exact cent formula across 24 randomized #{type} paychecks" do
        random = Random.new(713)
        24.times do
          taxable_cents = random.rand(160_000..230_000)
          contribution_cents = random.rand(1..50_000)
          contribution = contribution_cents.to_d / 100
          gross = (taxable_cents + contribution_cents).to_d / 100
          item = paycheck(type:, frequency: "monthly", gross:, contribution:)

          # Every sample falls in Single's 10% band after the $8,600
          # adjustment. Use integer cents and an independent rational formula.
          expected_cents = Rational(taxable_cents * 12 - 1_660_000, 120).round
          expect(item).to have_attributes(gross_pay: gross, retirement_payment: contribution, withholding_tax: expected_cents.to_d / 100)
        end
      end
    end
  end

  it "uses imported Social Security and Medicare caps at and across the thresholds" do
    config = apply
    simulate_year_activation
    verify(config)
    calc = calculator
    wages = calc.calculate(gross_pay: 70, reported_tips: 30, ytd_ss_taxable_wages: 192_250)
    expect(wages).to include(social_security_taxable_wages: 40, social_security_taxable_tips: 10,
      social_security: 3.10, employer_social_security: 3.10, medicare: 1.02, employer_medicare: 1.02)
    expect(calc.calculate(gross_pay: 50, ytd_gross: 199_950)).to include(social_security: 0, additional_medicare: 0)
    expect(calc.calculate(gross_pay: 100, ytd_gross: 199_950)).to include(additional_medicare_taxable_wages: 50,
      additional_medicare: 0.45, medicare: 1.90, employer_medicare: 1.45)
    expect(calc.calculate(gross_pay: 100, ytd_gross: 200_000)).to include(additional_medicare: 0.90)
  end

  it "calculates, previews, approves and commits adjacent pay-date years independently of the admin default" do
    load Rails.root.join("db/seeds/tax_configs.rb")
    config_2026 = AnnualTaxConfig.for_year(2026)
    config_2027 = apply
    company = create(:company, next_check_number: 5000, auto_create_fit_check: false)
    admin = create(:user, company: company, organization: company.organization, role: "admin")
    employee = create(:employee, :hourly, company: company, pay_rate: 50, pay_frequency: "biweekly",
      payment_delivery_method: "paper_check", hire_date: Date.new(2025, 1, 1))
    EmployeeW4Election.create!(
      **EmployeeW4Election::DEFAULT_PROFILE_ATTRIBUTES.except(:w4_effective_on).merge(
        filing_status: "married", w4_step2_multiple_jobs: true, w4_dependent_credit: 2300,
        additional_withholding: 20, w4_form_version: 2026
      ),
      employee: employee, company: company, effective_on: Date.new(2026, 12, 1), source: "staff", reason: "Synthetic signed W-4"
    )

    december = create(:pay_period, company: company, start_date: Date.new(2026, 12, 6), end_date: Date.new(2026, 12, 19),
      pay_date: Date.new(2026, 12, 31))
    january = create(:pay_period, company: company, start_date: Date.new(2026, 12, 20), end_date: Date.new(2026, 12, 31),
      pay_date: Date.new(2027, 1, 1))
    dec_item, jan_item = [ december, january ].map do |period|
      create(:payroll_item, company: company, employee: employee, pay_period: period, hours_worked: 50, pay_rate: 50)
    end

    config_2027.activate!
    expect { jan_item.calculate! }.to raise_error(AnnualTaxConfig::UnverifiedTaxYearError)
    dec_item.calculate!
    expect(dec_item.tax_rule_snapshot).to include("tax_year" => 2026, "withholding_method" => "irs_pub_15_t_worksheet_1a_2026")
    december.update!(status: "calculated")
    old_lifecycle = PayPeriodLifecycleService.new(pay_period: december, actor: admin)
    old_lifecycle.approve!
    old_lifecycle.commit!(expected_next_check_number: 5000)

    expect(EmployeeYearFicaContext.new(employee: employee, year: 2026).cumulative_wages).to eq(2_500)
    expect(EmployeeYearFicaContext.new(employee: employee, year: 2027).cumulative_wages).to eq(0)

    config_2026.activate!
    simulate_year_activation
    verify(config_2027)
    expect { jan_item.update!(check_date: Date.new(2026, 12, 31)) }.to raise_error(ActiveRecord::RecordInvalid, /Check date must be in 2027/)
    jan_item.reload.update!(check_date: Date.new(2027, 1, 2))
    jan_item.calculate!
    expect(jan_item.withholding_tax + jan_item.additional_withholding).to eq(145.08.to_d)
    expect(jan_item.social_security_tax).to eq(155.to_d)
    expect(jan_item.tax_rule_snapshot).to include("tax_year" => 2027, "withholding_method" => Worksheet1a::METHOD)
    expect(PayrollPreviewPdf.generate(pay_period: january, company: company, part: "all_stubs")).to start_with("%PDF")
    expect(jan_item.reload.check_number).to be_nil
    january.update!(status: "calculated")
    lifecycle = PayPeriodLifecycleService.new(pay_period: january, actor: admin)
    snapshot = jan_item.tax_rule_snapshot.deep_dup
    tampered = snapshot.deep_dup
    tampered["worksheet_inputs"]["filings"].first["schedules"]["step2"][0]["base_tax"] = "0.01"
    jan_item.update_columns(tax_rule_snapshot: tampered)
    expect { lifecycle.approve! }.to raise_error(ActiveRecord::RecordInvalid, /Recalculate payroll/)

    jan_item.update_columns(tax_rule_snapshot: snapshot)
    january.reload
    lifecycle.approve!
    jan_item.update_columns(tax_rule_snapshot: tampered)
    expect { lifecycle.commit!(expected_next_check_number: 5001) }.to raise_error(ActiveRecord::RecordInvalid, /Recalculate payroll/)
    expect(january.reload).to be_approved

    jan_item.update_columns(tax_rule_snapshot: snapshot)
    lifecycle.commit!(expected_next_check_number: 5001)
    expect(january.reload).to be_committed
    expect(jan_item.reload.check_number).to eq("5001")
    corrected = { original_pay_period: january, employee: employee, corrected_inputs: { hours_worked: 51 } }
    baseline = IssueCorrectivePaycheckService.preview(**corrected)
    expect(baseline.fetch(:deltas)).to include(gross_pay: 50, withholding_tax: 6)

    revised = manifest.deep_dup
    revised["source"]["revision"] = "Synthetic 2027 post-commit revision"
    revised["fica"]["ss_rate"] = "0.061"
    revised["filings"].find { |filing| filing["filing_status"] == "married" }.dig("schedules", "step2", 2)["rate"] = "0.13"
    verify(apply(importer_for(revised), replace_review_digest: config_2027.reload.review_digest,
      replacement_approval: "Synthetic second review", replacement_approved_by: actor.id))
    replay = calculator(filing_status: "married", pay_frequency: "biweekly", w4_step2_multiple_jobs: true,
      rule_snapshot: jan_item.tax_rule_snapshot)
    expect(replay.calculate_withholding(2_500, w4_dependent_credit: 2_300)).to eq(jan_item.withholding_tax)
    expect(IssueCorrectivePaycheckService.preview(**corrected).fetch(:deltas)).to eq(baseline.fetch(:deltas))
    supplemental, correction = IssueCorrectivePaycheckService.issue!(**corrected, pay_date: Date.new(2027, 1, 4),
      reason: "Synthetic late hour", actor: admin)
    expect(supplemental).to be_committed
    expect(correction).to have_attributes(gross_pay: 50, withholding_tax: 6, social_security_tax: "3.10".to_d)
    expect(correction.tax_rule_snapshot.fetch("tax_year_rules_digest")).to eq(snapshot.fetch("tax_year_rules_digest"))
  end

  it "finalizes a 2027 contractor paycheck without wage withholding or FICA" do
    config = apply
    simulate_year_activation
    verify(config)
    company = create(:company, next_check_number: 6000, auto_create_fit_check: false)
    admin = create(:user, company:, role: "admin")
    contractor = create(:employee, :contractor, company:, pay_rate: 1500)
    period = create(:pay_period, company:, start_date: Date.new(2027, 1, 1), end_date: Date.new(2027, 1, 14),
      pay_date: Date.new(2027, 1, 19))
    item = create(:payroll_item, company:, employee: contractor, pay_period: period, employment_type: "contractor", pay_rate: 1500)
    item.calculate!
    period.update!(status: "calculated")
    lifecycle = PayPeriodLifecycleService.new(pay_period: period, actor: admin)
    lifecycle.approve!
    lifecycle.commit!(expected_next_check_number: 6000)

    expect(period.reload).to be_committed
    expect(item.reload).to have_attributes(gross_pay: 1500, net_pay: 1500, withholding_tax: 0, social_security_tax: 0, medicare_tax: 0)
    expect(item.tax_rule_snapshot).to include("engine" => "contractor_no_withholding", "tax_year" => 2027,
      "tax_year_rules_digest" => config.rules_digest)
  end

  it "preserves the pinned 2026 digest and checked-schedule one-cent behavior after 2027 import" do
    load Rails.root.join("db/seeds/tax_configs.rb")
    config = AnnualTaxConfig.for_year(2026)
    engine = calculator(tax_year: 2026, w4_step2_multiple_jobs: true)
    original = engine.rule_snapshot
    expect(config.rules_digest("single")).to eq("255df7ae079e543ccb58b98c461ad098f8491ab78d46bf12b82798a9ad3ec46e")
    expect(engine.calculate_withholding(11_500)).to eq(2488.92.to_d)

    apply.activate!
    live = calculator(tax_year: 2026, w4_step2_multiple_jobs: true)
    replay = calculator(tax_year: 2026, w4_step2_multiple_jobs: true, rule_snapshot: original)
    expect(live.rule_snapshot.to_json).to eq(original.to_json)
    expect(replay.rule_snapshot.to_json).to eq(original.to_json)
    expect(live.calculate(gross_pay: 11_500).to_json).to eq(replay.calculate(gross_pay: 11_500).to_json)
  end
end
