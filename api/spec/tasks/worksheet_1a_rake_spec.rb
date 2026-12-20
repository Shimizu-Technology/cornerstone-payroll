# frozen_string_literal: true

require "rails_helper"
require "rake"
require "tmpdir"
require Rails.root.join("../scripts/tax/audit_worksheet_1a_manifest")

RSpec.describe "Worksheet 1A day-of tooling" do
  describe "tax:readiness_report" do
    before do
      Rails.application.load_tasks unless Rake::Task.task_defined?("tax:readiness_report")
    end

    def run_report(env_overrides = {})
      prior = env_overrides.keys.index_with { |key| ENV[key] }
      env_overrides.each { |key, value| ENV[key] = value }
      output = StringIO.new
      original_stdout = $stdout
      $stdout = output
      task = Rake::Task["tax:readiness_report"]
      task.reenable
      task.invoke
      JSON.parse(output.string)
    ensure
      $stdout = original_stdout
      prior&.each { |key, value| ENV[key] = value }
    end

    it "reports all 2027 blockers before import and verification" do
      report = run_report("TAX_YEAR" => "2027", "AS_OF" => "2026-12-06")
      expect(report).to include(
        "tax_year" => 2027,
        "ready_for_live_payroll" => false,
        "supported_withholding_year" => true,
        "annual_tax_config" => nil,
        "retirement_limits" => nil,
        "information_return_threshold_1099_nec" => nil
      )
      expect(report.fetch("w4_form_edition")).to include(
        "registered" => true, "year" => 2027, "available_on" => "2027-01-01", "paper_available_on" => "2026-12-19", "exempt_renewal_deadline" => "2028-02-15",
        "step3_child_amount" => "2300.0", "template_sha256" => "46313fcddfb5c3f0d842c79f9a511e1aa61f5c561f02f7f29ed8e55aa43c269f")
      expect(report.fetch("advisories")).not_to include(a_string_including("W4FormEdition"))
      expect(report.fetch("blockers")).to include(
        a_string_including("AnnualTaxConfig row for 2027 is missing"),
        a_string_including("AnnualRetirementLimit for 2027 is missing")
      )
      expect(report.fetch("blockers")).not_to include(a_string_including("supported_withholding_year?"))
    end

    it "reports the unsupported-year blocker for 2028" do
      report = run_report("TAX_YEAR" => "2028", "AS_OF" => "2026-12-06")
      expect(report).to include("tax_year" => 2028, "ready_for_live_payroll" => false, "supported_withholding_year" => false)
      expect(report.fetch("blockers")).to include(a_string_including("supported_withholding_year?(2028) is false"))
    end

    it "turns ready_for_live_payroll green once 2027 is supported, imported, verified, and retirement limits exist" do
      projection = JSON.parse(Rails.root.join("spec/fixtures/worksheet_1a/projected_2027.json").read)
      source_pdf = "%PDF-1.7\nSynthetic IRS Pub 15-T\n"
      manifest = projection.merge("source" => {
        "status" => "final", "tax_year" => 2027, "revision" => "Synthetic 2027 final",
        "url" => Worksheet1a.archived_url(2027), "sha256" => Digest::SHA256.hexdigest(source_pdf),
        "pages" => [ 10, 12 ]
      })
      operator = create(:user, role: "accountant")
      admin = create(:user, role: "admin")

      importer = Worksheet1aImport.new(manifest.to_json, source_pdf: source_pdf)
      config = importer.apply!(approved_manifest_sha256: importer.dry_run.fetch(:manifest_sha256), imported_by: operator.id)

      config.verify!(actor: admin, source_note: "Synthetic CPA sign-off", reviewed_digest: config.review_digest)

      AnnualRetirementLimit.create!(
        tax_year: 2027, elective_deferral_limit: 25_500, catch_up_limit: 8_500,
        enhanced_catch_up_limit: 11_750, roth_catch_up_wage_threshold: 155_000,
        annual_additions_limit: 75_000, compensation_limit: 375_000,
        source_name: "IRS Notice 2026-66", source_url: "https://www.irs.gov/pub/irs-drop/n-26-66.pdf"
      )

      report = run_report("TAX_YEAR" => "2027", "AS_OF" => "2026-12-20")
      expect(report).to include(
        "ready_for_live_payroll" => true,
        "blockers" => [],
        "supported_withholding_year" => true
      )
      expect(report.dig("annual_tax_config", "verification_status")).to eq("verified")
      expect(report.dig("annual_tax_config", "final_worksheet_1a")).to be(true)
      expect(report.dig("annual_tax_config", "usable_withholding")).to be(true)
      expect(report.dig("annual_tax_config", "bracket_counts")).to eq(
        "head_of_household" => { "standard" => 8, "step2" => 8 },
        "married" => { "standard" => 8, "step2" => 8 },
        "single" => { "standard" => 8, "step2" => 8 }
      )
      expect(report.dig("tax_year_readiness", "verified_years")).to include(2027)
    end
  end

  describe Worksheet1aManifestAudit do
    let(:projection_raw) { Rails.root.join("spec/fixtures/worksheet_1a/projected_2027.json").read }
    let(:source_pdf) { "%PDF-1.7\nSynthetic final PDF\n" }
    let(:final_manifest) do
      JSON.parse(projection_raw).merge("source" => {
        "status" => "final", "tax_year" => 2027, "revision" => "Pub 15-T (2027)",
        "url" => "https://www.irs.gov/pub/irs-prior/p15t--2027.pdf",
        "sha256" => Digest::SHA256.hexdigest(source_pdf), "pages" => [ 10, 12 ]
      })
    end

    it "rejects draft/projection manifests unless --allow-draft is passed" do
      expect {
        described_class.audit(manifest_bytes: projection_raw)
      }.to raise_error(ArgumentError, /source\.status must be 'final'/)

      draft = described_class.audit(manifest_bytes: projection_raw, allow_draft: true)
      expect(draft.fetch(:warnings)).to include(a_string_including("DRAFT/PROJECTION MODE"))
    end

    it "matches Worksheet1a.digest, emits 48 audit rows, and reproduces all 30 golden cases independently" do
      manifest_bytes = final_manifest.to_json
      result = described_class.audit(manifest_bytes: manifest_bytes, source_pdf_bytes: source_pdf)
      importer = Worksheet1aImport.new(manifest_bytes, source_pdf: source_pdf)

      expect(result.fetch(:source_pdf_matched)).to be(true)
      expect(result.fetch(:manifest_sha256)).to eq(importer.dry_run.fetch(:manifest_sha256))
      expect(result.fetch(:dataset_sha256)).to eq(importer.dry_run.fetch(:dataset_sha256))
      expect(result.fetch(:row_audit).size).to eq(48)
      expect(result.fetch(:matches_2026_standard)).to be(false)

      cases = JSON.parse(Rails.root.join("spec/fixtures/worksheet_1a/projected_2027_golden.json").read)
      Dir.mktmpdir do |dir|
        rows_csv = File.join(dir, "rows.csv")
        golden_csv = File.join(dir, "golden.csv")
        described_class.write_rows_csv(rows_csv, result)
        described_class.write_golden_csv(golden_csv, result.fetch(:dataset), cases)

        rows = CSV.read(rows_csv, headers: true)
        expect(rows.size).to eq(48)

        golden = CSV.read(golden_csv, headers: true)
        expect(golden.size).to eq(30)
        golden.each_with_index do |csv_row, idx|
          expect(csv_row["formula_adjusted_X"]).to start_with("=MAX(0,")
          expect(csv_row["formula_tentative_T"]).to start_with("=")
          expect(csv_row["formula_total_withholding"]).to start_with("=ROUND(MAX(0,")
          expect(BigDecimal(csv_row["independent_total_withholding"])).to eq(BigDecimal(cases[idx].fetch("withholding")))
        end
      end
    end
  end
end
