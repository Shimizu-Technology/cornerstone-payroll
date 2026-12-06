# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Tax-year verification" do
  include ActiveSupport::Testing::TimeHelpers
  def calculator(year, **options)
    GuamTaxCalculatorV2.new(tax_year: year, filing_status: "single", pay_frequency: "biweekly", **options)
  end

  def complete_config(year)
    config = create(:annual_tax_config, tax_year: year)
    FilingStatusConfig::FILING_STATUSES.each do |status|
      filing = create(:filing_status_config, annual_tax_config: config, filing_status: status)
      create(:tax_bracket, filing_status_config: filing, bracket_order: 1, max_income: nil)
    end
    config.reload
  end

  it "copies 2026 into a draft that cannot calculate even when active" do
    complete_config(2026)
    copy = AnnualTaxConfig.create_from_previous(2027, source_year: 2026)
    copy.activate!

    expect(copy.reload.verification_status).to eq("draft")
    expect(copy.verified_by).to be_nil
    expect(AnnualTaxConfig.current(2027)).to be_nil
    expect { calculator(2027) }.to raise_error(ArgumentError, /2027 tax tables have not been verified/)
  end

  it "fails closed for a missing year" do
    expect { calculator(2029) }.to raise_error(ArgumentError, /2029 withholding can't be verified yet/)
  end

  it "calculates a verified historical year with its configured wage base and records verification evidence" do
    config = complete_config(2025)
    config.update!(ss_wage_base: 192_300)
    admin = create(:user, role: "admin")
    config.verify!(actor: admin, source_note: "Synthetic fixture: SSA https://www.ssa.gov/oact/COLA/cbb.html", reviewed_digest: config.review_digest)

    expect(config.verified_by).to eq(admin.id.to_s)
    expect(config.verified_at).to be_present
    expect(calculator(2025).calculate(gross_pay: 1000, ytd_gross: 192_000)[:social_security]).to eq(18.60)
  end

  it "does not permit verification without source evidence or complete withholding tables" do
    config = create(:annual_tax_config, tax_year: 2026)
    admin = create(:user, role: "admin")
    expect { config.verify!(actor: admin, source_note: "") }.to raise_error(ArgumentError, /source/i)
    expect { config.verify!(actor: admin, source_note: "Synthetic review") }.to raise_error(ArgumentError, /withholding/i)
  end

  it "preserves inactive historical snapshot replay after current rules become draft" do
    config = complete_config(2026)
    config.verify!(actor: create(:user, role: "admin"), source_note: "Synthetic historical rules", reviewed_digest: config.review_digest)
    original = calculator(2026)
    snapshot = original.rule_snapshot
    expected = original.calculate(gross_pay: 2000)
    config.update!(ss_wage_base: 1)

    expect(config.reload).not_to be_verified
    expect(calculator(2026, rule_snapshot: snapshot).calculate(gross_pay: 2000)).to eq(expected)
  end

  it "invalidates verification when a rate or bracket changes" do
    config = complete_config(2026)
    config.verify!(actor: create(:user, role: "admin"), source_note: "Synthetic review", reviewed_digest: config.review_digest)
    config.tax_brackets.first.update!(rate: 0.22)
    expect(config.reload).not_to be_verified
  end

  it "reports the upcoming year starting 60 days before January" do
    complete_config(2026)
    travel_to(Time.zone.local(2026, 11, 1)) do
      expect(TaxYearReadiness.new.as_json[:warnings].map { |warning| warning[:tax_year] }).not_to include(2027)
    end
    travel_to(Time.zone.local(2026, 11, 2)) do
      expect(TaxYearReadiness.new.as_json[:warnings].map { |warning| warning[:tax_year] }).to include(2027)
    end
  end

  it "seeds only sourced 2027 FICA values and keeps withholding and retirement absent" do
    load Rails.root.join("db/seeds/tax_config_2027_draft.rb")
    config = AnnualTaxConfig.for_year(2027)
    expect(config.ss_wage_base).to eq(192_300)
    expect(config).not_to be_verified
    expect(config.filing_status_configs).to be_empty
    expect(AnnualRetirementLimit.find_by(tax_year: 2027)).to be_nil
    expect(config.source_references).to include("https://www.ssa.gov/oact/COLA/cbb.html")
    config.update!(ss_wage_base: 192_301)
    load Rails.root.join("db/seeds/tax_config_2027_draft.rb")
    expect(config.reload.ss_wage_base).to eq(192_301)
  end

  it "cannot use a future legacy tax table to bypass a missing annual year" do
    create(:tax_table, tax_year: 2027)
    create(:tax_table, tax_year: 2028)
    expect { AnnualTaxConfig.require_verified!(2027) }.to raise_error(ArgumentError, /2027 tax tables have not been verified/)
    expect { AnnualTaxConfig.require_verified!(2028) }.to raise_error(ArgumentError, /2028 withholding can't be verified yet/)
  end

  it "surfaces upcoming verification failures in production readiness" do
    travel_to(Time.zone.local(2026, 11, 2)) do
      report = ProductionReadiness.new.run(live: false)
      check = report.failures.find { |failure| failure.name == "2027 payroll tax tables are verified" }
      expect(check.detail).to include("2027 tax tables have not been verified")
    end
  end

  it "checks verification again when a live calculator was initialized before an edit" do
    config = complete_config(2026)
    config.verify!(actor: create(:user, role: "admin"), source_note: "Synthetic review", reviewed_digest: config.review_digest)
    live = calculator(2026)
    config.update!(ss_wage_base: 192_300)
    expect { live.calculate(gross_pay: 1000) }.to raise_error(ArgumentError, /2026 tax tables have not been verified/)
  end

  it "includes already scheduled January pay dates before the 60-day window" do
    create(:pay_period, start_date: Date.new(2027, 1, 1), end_date: Date.new(2027, 1, 14), pay_date: Date.new(2027, 1, 15))
    expect(TaxYearReadiness.new(today: Date.new(2026, 10, 24)).as_json[:warnings].map { |warning| warning[:tax_year] }).to include(2027)
  end

  [ 2025, 2026 ].each do |year|
    it "requires recalculation of pre-verification results and rejects stale #{year} rules at commit" do
      travel_to(Time.zone.local(2026, 10, 24, 12)) do
        config = complete_config(year)
        config.update!(ss_wage_base: 192_300)
        period = create(:pay_period, :calculated, start_date: Date.new(year, 1, 1), end_date: Date.new(year, 1, 14), pay_date: Date.new(year, 1, 15))
        employee = create(:employee, company: period.company)
        item = create(:payroll_item, employee: employee, pay_period: period, hours_worked: 40,
          tax_rule_snapshot: { "engine" => "annual_tax_config_v2", "tax_year" => year })
        admin = create(:user, role: "admin")
        config.verify!(actor: admin, source_note: "Synthetic January review", reviewed_digest: config.review_digest)
        expect { period.update!(status: "approved") }.to raise_error(ActiveRecord::RecordInvalid, /Recalculate payroll/)

        PayrollCalculator.for(employee, item).calculate
        item.save!
        period.reload.update!(status: "calculated")
        period.update!(status: "approved")
        expect(item.tax_rule_snapshot["tax_year_verification_at"]).to eq(config.verified_at.utc.iso8601(6))

        config.update!(ss_wage_base: 192_400)
        config.verify!(actor: admin, source_note: "Synthetic revised review", reviewed_digest: config.review_digest)
        expect { period.update!(status: "committed") }.to raise_error(ActiveRecord::RecordInvalid, /Recalculate payroll/)
        expect(period.reload.status).to eq("approved")
      end
    end
  end

  [ 2025, 2026 ].each do |year|
    it "records verification evidence for a contractor-only #{year} run through approval and commit" do
      config = complete_config(year)
      config.verify!(actor: create(:user, role: "admin"), source_note: "Synthetic January review", reviewed_digest: config.review_digest)
      period = create(:pay_period, :calculated, start_date: Date.new(year, 1, 1), end_date: Date.new(year, 1, 14), pay_date: Date.new(year, 1, 15))
      employee = create(:employee, :contractor, company: period.company)
      item = create(:payroll_item, employee: employee, pay_period: period)
      PayrollCalculator.for(employee, item).calculate
      item.save!
      config.activate!
      expect(item.tax_rule_snapshot["tax_year_verification_at"]).to eq(config.verified_at.utc.iso8601(6))
      expect { period.reload.update!(status: "approved") }.not_to raise_error
      expect { period.reload.update!(status: "committed") }.not_to raise_error
    end
  end

  it "checks stale annual rules for retired checks whose payroll remains financially included" do
    config = complete_config(2026)
    admin = create(:user, role: "admin")
    config.verify!(actor: admin, source_note: "Synthetic original review", reviewed_digest: config.review_digest)
    period = create(:pay_period, :calculated, start_date: Date.new(2026, 1, 1), end_date: Date.new(2026, 1, 14), pay_date: Date.new(2026, 1, 15))
    item = create(:payroll_item, employee: create(:employee, company: period.company), pay_period: period)
    PayrollCalculator.for(item.employee, item).calculate
    item.save!
    period.reload.update!(status: "approved")
    item.update!(voided: true, void_reason: "Synthetic retired payment instrument")
    expect(period.payroll_items.financially_reportable).to include(item)
    config.update!(ss_wage_base: 192_300)
    config.verify!(actor: admin, source_note: "Synthetic revised review", reviewed_digest: config.review_digest)
    expect { period.reload.update!(status: "committed") }.to raise_error(ActiveRecord::RecordInvalid, /Recalculate payroll/)
  end

  it "blocks approval and commit with a draft without changing the saved state" do
    complete_config(2026)
    AnnualTaxConfig.create_from_previous(2027, source_year: 2026)
    period = create(:pay_period, start_date: Date.new(2027, 1, 1), end_date: Date.new(2027, 1, 14), pay_date: Date.new(2027, 1, 15))
    %w[approved committed].each do |status|
      expect { period.update!(status: status) }.to raise_error(ActiveRecord::RecordInvalid, /2027 tax tables have not been verified/)
      expect(period.reload.status).to eq("draft")
    end
  end

  { 2027 => /2027 tax tables have not been verified/, 2028 => /2028 withholding can't be verified yet/ }.each do |year, hold|
    it "blocks calculation, approval and commit even when #{year} was manually marked verified" do
      config = complete_config(year)
      config.update_columns(verification_status: "verified", verified_at: Time.current, verified_by: "manual update")
      period = create(:pay_period, :calculated, start_date: Date.new(year, 1, 1), end_date: Date.new(year, 1, 14), pay_date: Date.new(year, 1, 15))
      item = build(:payroll_item, employee: create(:employee, company: period.company), pay_period: period)

      expect { PayrollCalculator.for(item.employee, item) }.to raise_error(ArgumentError, hold)
      %w[approved committed].each do |status|
        expect { period.update!(status: status) }.to raise_error(ActiveRecord::RecordInvalid, hold)
        expect(period.reload.status).to eq("calculated")
      end
      readiness = TaxYearReadiness.new(today: Date.new(year - 1, 11, 30)).as_json
      expect(readiness[:verified_years]).not_to include(year)
      expect(readiness[:warnings]).to include(tax_year: year, message: AnnualTaxConfig.unverified_message(year))
    end
  end

  # The 2027 supported-year switch may merge before the final IRS tables are
  # verified. Each pre-verification state must still refuse live payroll.
  describe "2027 supported-year switch without a verified final config" do
    let(:source_pdf) { "%PDF-1.7\nSynthetic IRS publication evidence for activation tests only\n" }

    def import_final_draft
      manifest = JSON.parse(Rails.root.join("spec/fixtures/worksheet_1a/projected_2027.json").read).merge("source" => {
        "status" => "final", "tax_year" => 2027, "revision" => "Synthetic 2027 test publication", "url" => Worksheet1a.archived_url(2027),
        "sha256" => Digest::SHA256.hexdigest(source_pdf), "pages" => [ 10, 12 ]
      })
      importer = Worksheet1aImport.new(manifest.to_json, source_pdf: source_pdf)
      importer.apply!(approved_manifest_sha256: importer.dry_run.fetch(:manifest_sha256), imported_by: create(:user, role: "accountant").id)
    end

    {
      "no 2027 config" => -> { },
      "the FICA-only seed" => -> { load Rails.root.join("db/seeds/tax_config_2027_draft.rb") },
      "an imported final Worksheet 1A draft awaiting review" => -> { import_final_draft },
      "a final Worksheet 1A import marked verified without a reviewer" => lambda {
        import_final_draft.update_columns(verification_status: "verified")
      },
      "a verified final import whose rules were changed afterwards" => lambda {
        config = import_final_draft
        config.verify!(actor: create(:user, role: "admin"), source_note: "Synthetic reviewer decision", reviewed_digest: config.review_digest)
        config.config_for("single").update_columns(standard_deduction: 1)
      }
    }.each do |state, setup|
      it "refuses 2027 calculation, approval and commit with #{state}" do
        instance_exec(&setup)
        period = create(:pay_period, :calculated, start_date: Date.new(2026, 12, 14), end_date: Date.new(2026, 12, 27), pay_date: Date.new(2027, 1, 1))
        item = build(:payroll_item, employee: create(:employee, company: period.company), pay_period: period)

        expect(AnnualTaxConfig.supported_withholding_year?(2027)).to be(true)
        expect(AnnualTaxConfig.verified_for_year?(2027)).to be(false)
        expect(AnnualTaxConfig.current(2027)).to be_nil
        expect { AnnualTaxConfig.require_verified!(2027) }.to raise_error(AnnualTaxConfig::UnverifiedTaxYearError, /2027 tax tables have not been verified/)
        expect { calculator(2027) }.to raise_error(AnnualTaxConfig::UnverifiedTaxYearError, /2027 tax tables have not been verified/)
        expect { PayrollCalculator.for(item.employee, item) }.to raise_error(AnnualTaxConfig::UnverifiedTaxYearError)
        %w[approved committed].each do |status|
          expect { period.update!(status: status) }.to raise_error(ActiveRecord::RecordInvalid, /2027 tax tables have not been verified/)
          expect(period.reload.status).to eq("calculated")
        end
        expect(TaxYearReadiness.new(today: Date.new(2026, 12, 6)).as_json[:verified_years]).not_to include(2027)
      end
    end
  end
end
