# frozen_string_literal: true

require "rails_helper"

# Pending until spec/fixtures/worksheet_1a/final_2027*.json hold the reviewed
# final IRS Pub 15-T (2027) values. See spec/fixtures/worksheet_1a/README.md.
RSpec.describe "Final 2027 Worksheet 1A golden fixtures" do
  let(:fixtures) { Rails.root.join("spec/fixtures/worksheet_1a") }
  let(:manifest) { JSON.parse(fixtures.join("final_2027.json").read) }
  let(:vectors) { JSON.parse(fixtures.join("final_2027_golden.json").read) }
  let(:stand_in_pdf) { "%PDF-1.7\nStand-in for the final IRS Pub 15-T (2027) PDF, which is not committed\n" }
  let(:actor) { create(:user, role: "admin") }

  def placeholder?(data)
    data.is_a?(Hash) && data["placeholder"] == true
  end

  def import_final
    data = manifest.merge("source" => manifest.fetch("source").merge("sha256" => Digest::SHA256.hexdigest(stand_in_pdf)))
    importer = Worksheet1aImport.new(data.to_json, source_pdf: stand_in_pdf)
    importer.apply!(approved_manifest_sha256: importer.dry_run.fetch(:manifest_sha256), imported_by: create(:user, role: "accountant").id)
  end

  def calculator(filing_status: "single", pay_frequency: "monthly", **options)
    GuamTaxCalculatorV2.new(tax_year: 2027, filing_status:, pay_frequency:, **options)
  end

  before do
    placeholders = [ manifest, vectors ].count { |data| placeholder?(data) }
    skip "Waiting for the final IRS Pub 15-T (2027). Fill both final_2027 fixtures on the day (see README.md)." if placeholders == 2
    expect(placeholders).to eq(0), "Fill final_2027.json and final_2027_golden.json together"
  end

  it "holds a final IRS source, not the early-release draft or a projection" do
    source = manifest.fetch("source")

    expect(manifest.fetch("tax_year")).to eq(2027)
    expect(Worksheet1a.final_source?(source.merge("schema_version" => 1), 2027)).to be(true)
    expect(source.fetch("revision")).not_to match(/draft|projection|projected|early.release|synthetic|test/i)
  end

  it "imports all 48 rows as a draft that still refuses 2027 payroll until verified" do
    config = import_final

    expect(config).to be_final_worksheet_1a
    expect(config).not_to be_verified
    expect(config.worksheet_dataset.fetch("filings").to_h { |filing| [ filing.fetch("filing_status"), filing.fetch("schedules").transform_values(&:size) ] })
      .to eq(FilingStatusConfig::FILING_STATUSES.index_with { { "standard" => 8, "step2" => 8 } })
    expect(AnnualTaxConfig.current(2027)).to be_nil
    expect { calculator }.to raise_error(AnnualTaxConfig::UnverifiedTaxYearError, /2027 tax tables have not been verified/)
  end

  it "matches every independently checked golden case after verification" do
    config = import_final
    config.verify!(actor:, source_note: "Final 2027 golden fixture review", reviewed_digest: config.review_digest)

    expect(vectors.size).to be >= 30
    expect(vectors.map { |vector| vector.fetch("filing_status") }.uniq).to match_array(FilingStatusConfig::FILING_STATUSES)
    expect(vectors.map { |vector| vector.fetch("periods") }.uniq).to match_array([ 52, 26, 24, 12 ])
    expect(vectors.map { |vector| vector.fetch("checked") }.uniq).to match_array([ true, false ])
    vectors.each do |vector|
      calc = calculator(filing_status: vector.fetch("filing_status"), pay_frequency: GuamTaxCalculatorV2::PAY_FREQUENCIES.key(vector.fetch("periods")),
        w4_step2_multiple_jobs: vector.fetch("checked"), w4_step4a_other_income: vector.fetch("other_income").to_d,
        w4_step4b_deductions: vector.fetch("deductions").to_d)
      actual = calc.calculate_withholding(vector.fetch("wages").to_d, w4_dependent_credit: vector.fetch("credit").to_d)
      expect(actual + vector.fetch("extra").to_d).to eq(vector.fetch("withholding").to_d), "golden case #{vector.fetch('case')}"
    end
  end

  # IRS rounds Step 2 thresholds to whole dollars, so adjacent bands can differ
  # by cents at a boundary. A jump of a dollar or more means a transcription error.
  it "selects the right band a cent either side of every boundary without a dollar jump" do
    tax = ->(row, wages) { row.fetch("base_tax").to_d + row.fetch("rate").to_d * (wages - row.fetch("excess_threshold").to_d) }
    manifest.fetch("filings").each do |filing|
      filing.fetch("schedules").each do |schedule, rows|
        rows.each_cons(2) do |lower, upper|
          boundary = upper.fetch("min_income").to_d
          label = "#{filing.fetch('filing_status')} #{schedule} at #{boundary.to_s('F')}"

          expect(Worksheet1a.tentative_annual_tax(boundary - 0.01.to_d, rows)).to eq(tax.call(lower, boundary - 0.01.to_d)), label
          expect(Worksheet1a.tentative_annual_tax(boundary, rows)).to eq(tax.call(upper, boundary)), label
          expect(Worksheet1a.tentative_annual_tax(boundary + 0.01.to_d, rows)).to eq(tax.call(upper, boundary + 0.01.to_d)), label
          expect((tax.call(lower, boundary) - tax.call(upper, boundary)).abs).to be < 1, label
        end
      end
    end
  end
end
