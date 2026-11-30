# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Worksheet 1A for 2027 and later" do
  let(:projection) { Rails.root.join("spec/fixtures/worksheet_1a/projected_2027.json").read }
  let(:source_pdf) { "%PDF-1.7\nSynthetic IRS publication evidence for import tests only\n" }
  let(:manifest) do
    # Simulate a future reviewed release in memory. The checked-in projections
    # identify themselves as projections and fail the production import gate.
    JSON.parse(projection).merge("source" => {
      "status" => "final", "tax_year" => 2027, "revision" => "Synthetic test publication", "url" => "https://www.irs.gov/pub/irs-pdf/p15t.pdf",
      "sha256" => Digest::SHA256.hexdigest(source_pdf), "pages" => [ 10, 12 ]
    })
  end
  let(:actor) { create(:user, role: "admin") }

  def importer_for(data = manifest)
    Worksheet1aImport.new(data.to_json, source_pdf: source_pdf)
  end

  def apply(importer = importer_for, **options)
    importer.apply!(approved_manifest_sha256: importer.dry_run.fetch(:manifest_sha256), **options)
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

    config = apply(importer)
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
    expect(importer.dry_run.fetch(:action)).to eq("unchanged")
    expect { apply(importer) }.not_to change { [ config.reload.updated_at, TaxBracket.count, config.audit_logs.count ] }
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
    data["source"]["revision"] = "Synthetic corrected revision"
    data["filings"].first["schedules"]["step2"][2]["base_tax"] = "640.01"
    replacement = importer_for(data)
    original_digest = config.review_digest

    expect(replacement.dry_run).to include(action: "replace", current_review_digest: original_digest, current_status: "verified")
    expect { apply(replacement) }.to raise_error(ArgumentError, /requires the current review digest/)
    expect { apply(replacement, replace_review_digest: "stale", replacement_approval: "Synthetic approval") }.to raise_error(ArgumentError)
    expect(config.reload.review_digest).to eq(original_digest)

    updated = apply(replacement, replace_review_digest: original_digest, replacement_approval: "Synthetic approval")
    expect(updated.review_digest).not_to eq(original_digest)
    expect(updated).to be_final_worksheet_1a
    expect(updated).not_to be_verified
    expect(updated.verified_at).to be_nil
    expect { updated.verify!(actor:, source_note: "Synthetic review", reviewed_digest: original_digest) }.to raise_error(AnnualTaxConfig::StaleReviewError)
  end

  it "rejects illustrative sources, source mismatches, invalid decimal precision and malformed bands" do
    expect { Worksheet1aImport.new(projection) }.to raise_error(ArgumentError, /final IRS/)
    expect { importer_for(manifest.merge("tax_year" => 2028)) }.to raise_error(ArgumentError, /final IRS/)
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
        calc = calculator(filing_status:, pay_frequency: GuamTaxCalculatorV2::PAY_FREQUENCIES.key(vector.fetch("periods")),
          w4_step2_multiple_jobs: vector.fetch("checked"), w4_step4a_other_income: vector.fetch("other_income").to_d,
          w4_step4b_deductions: vector.fetch("deductions").to_d)
        actual = calc.calculate_withholding(vector.fetch("wages").to_d, w4_dependent_credit: vector.fetch("credit").to_d)
        expect(actual + vector.fetch("extra").to_d).to eq(vector.fetch("withholding").to_d), "golden case #{vector.fetch('case')} (#{filing_status})"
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
    config_2027.update!(ss_wage_base: 1)
    replay = calculator(filing_status: "married", pay_frequency: "biweekly", w4_step2_multiple_jobs: true,
      rule_snapshot: jan_item.tax_rule_snapshot)
    expect(replay.calculate_withholding(2_500, w4_dependent_credit: 2_300)).to eq(jan_item.withholding_tax)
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
