# frozen_string_literal: true

require "spec_helper"
require "json"
require_relative "../../../scripts/tax/diff_final_pub15t"

RSpec.describe Pub15tFinalDiff do
  let(:draft_manifest) do
    JSON.parse(File.read(File.expand_path("../fixtures/worksheet_1a/projected_2027.json", __dir__)))
  end

  def synthetic_pages(year: 2027, draft: false, line_1g_mfj: "12,900", line_1g_other: "8,600", married_row1_max: "$20,300")
    banner = draft ? "TREASURY/IRS AND OMB USE ONLY DRAFT\n" : ""
    watermark = draft ? "DRAFT                                                                 DRAFT\n" : ""
    cover = <<~TEXT
      #{banner}Publication 15-T
      Federal Income Tax Withholding Methods
      For use in #{year}
      #{watermark}Dec 10, 2026   Department of the Treasury Internal Revenue Service www.irs.gov
    TEXT

    worksheet_1a = <<~TEXT
      #{banner}Worksheet 1A. Employer's Withholding Worksheet for Percentage Method Tables for Automated Payroll Systems
      1g If the box in Step 2 of Form W-4 is checked, enter -0-. If the box is not checked, enter $#{line_1g_mfj} if the taxpayer
         is married filing jointly or $#{line_1g_other} otherwise
      1i Subtract line 1h from line 1e. If zero or less, enter -0-. This is the Adjusted Annual Wage Amount
      10                                                                  Publication 15-T (#{year})
    TEXT

    tables = <<~TEXT
      #{banner}#{year} Percentage Method Tables for Automated Payroll Systems and Withholding on Periodic Payments
      STANDARD Withholding Rate Schedules                    Form W-4, Step 2, Checkbox, Withholding Rate Schedules
      Married Filing Jointly                                 Married Filing Jointly
            $0      #{married_row1_max}       $0.00      0%      $0          $0       $16,600        $0.00      0%       $0
       $20,300       $45,900       $0.00     10%  $20,300     $16,600       $29,400        $0.00     10%  $16,600
       $45,900      $124,350   $2,560.00     12%  $45,900     $29,400       $68,625    $1,280.00     12%  $29,400
      $124,350      $238,550  $11,974.00     22% $124,350     $68,625      $125,725    $5,987.00     22%  $68,625
      $238,550      $436,950  $37,098.00     24% $238,550    $125,725      $224,925   $18,549.00     24% $125,725
      $436,950      $549,400  $84,714.00     32% $436,950    $224,925      $281,150   $42,357.00     32% $224,925
      $549,400      $813,950 $120,698.00     35% $549,400    $281,150      $413,425   $60,349.00     35% $281,150
      $813,950               $213,290.50     37% $813,950    $413,425                $106,645.25     37% $413,425
      Single or Married Filing Separately                    Single or Married Filing Separately
            $0        $8,000       $0.00      0%      $0          $0        $8,300        $0.00      0%       $0
        $8,000       $20,800       $0.00     10%   $8,000      $8,300       $14,700        $0.00     10%   $8,300
       $20,800       $60,025   $1,280.00     12%  $20,800     $14,700       $34,313      $640.00     12%  $14,700
       $60,025      $117,125   $5,987.00     22%  $60,025     $34,313       $62,863    $2,993.50     22%  $34,313
      #{watermark}$117,125      $216,325  $18,549.00     24% $117,125     $62,863      $112,463    $9,274.50     24%  $62,863
      $216,325      $272,550  $42,357.00     32% $216,325    $112,463      $140,575   $21,178.50     32% $112,463
      $272,550      $669,375  $60,349.00     35% $272,550    $140,575      $338,988   $30,174.50     35% $140,575
      $669,375               $199,237.75     37% $669,375    $338,988                 $99,618.88     37% $338,988
      Head of Household                                      Head of Household
            $0       $16,325       $0.00      0%      $0          $0       $12,463        $0.00      0%       $0
       $16,325       $34,575       $0.00     10%  $16,325     $12,463       $21,588        $0.00     10%  $12,463
       $34,575       $85,975   $1,825.00     12%  $34,575     $21,588       $47,288      $912.50     12%  $21,588
       $85,975      $125,425   $7,993.00     22%  $85,975     $47,288       $67,013    $3,996.50     22%  $47,288
      $125,425      $224,625  $16,672.00     24% $125,425     $67,013      $116,613    $8,336.00     24%  $67,013
      $224,625      $280,875  $40,480.00     32% $224,625    $116,613      $144,738   $20,240.00     32% $116,613
      $280,875      $677,675  $58,480.00     35% $280,875    $144,738      $343,138   $29,240.00     35% $144,738
      $677,675               $197,360.00     37% $677,675    $343,138                 $98,680.00     37% $343,138
      12                                                                  Publication 15-T (#{year})
    TEXT

    pages = [ cover, worksheet_1a, tables ]
    draft ? [ "Caution: DRAFT—NOT FOR FILING\n" ] + pages : pages
  end

  it "parses a final 2027 edition with zero diffs against the draft manifest" do
    extracted = described_class.extract_from_pages(synthetic_pages, target_year: 2027)
    diffs = described_class.diff_against_manifest(draft_manifest, extracted)

    expect(extracted[:is_final]).to be(true)
    expect(extracted[:is_draft]).to be(false)
    expect(extracted[:printed_pages]).to eq([ 10, 12 ])
    expect(extracted[:line_1g]).to eq("married" => "12900", "single" => "8600", "head_of_household" => "8600")
    expect(diffs).to be_empty
  end

  it "flags draft markers and refuses to build a final manifest from a draft" do
    extracted = described_class.extract_from_pages(synthetic_pages(draft: true), target_year: 2027)

    expect(extracted[:is_draft]).to be(true)
    expect(extracted[:is_final]).to be(false)
    expect do
      described_class.build_final_manifest(
        draft_manifest,
        extracted,
        url: "https://www.irs.gov/pub/irs-pdf/p15t.pdf",
        sha256: "a" * 64
      )
    end.to raise_error(ArgumentError, /draft markers/)
  end

  it "flags a wrong-year PDF and refuses to build a final manifest" do
    extracted = described_class.extract_from_pages(synthetic_pages(year: 2026), target_year: 2027)

    expect(extracted[:year_matches]).to be(false)
    expect(extracted[:is_final]).to be(false)
    expect do
      described_class.build_final_manifest(
        draft_manifest,
        extracted,
        url: "https://www.irs.gov/pub/irs-pdf/p15t.pdf",
        sha256: "a" * 64
      )
    end.to raise_error(ArgumentError, /year mismatch/)
  end

  it "reports cell and line 1g differences cleanly" do
    extracted = described_class.extract_from_pages(
      synthetic_pages(line_1g_mfj: "13,000", married_row1_max: "$20,400"),
      target_year: 2027
    )
    diffs = described_class.diff_against_manifest(draft_manifest, extracted)

    expect(diffs).to include(
      { type: "line_1g", filing_status: "married", draft: "12900", pdf: "13000" },
      { type: "cell", filing_status: "married", schedule: "standard", order: 1, field: "max_income", draft: "20300", pdf: "20400" }
    )
  end

  it "builds a final version-1 manifest when PDF is final and URL is official" do
    extracted = described_class.extract_from_pages(synthetic_pages, target_year: 2027)
    sha = "b" * 64
    final = described_class.build_final_manifest(
      draft_manifest,
      extracted,
      url: "https://www.irs.gov/pub/irs-prior/p15t--2027.pdf",
      sha256: sha
    )

    expect(final["source"]).to eq(
      "status" => "final",
      "tax_year" => 2027,
      "revision" => "IRS Publication 15-T (For use in 2027), Dec 10, 2026",
      "url" => "https://www.irs.gov/pub/irs-prior/p15t--2027.pdf",
      "pages" => [ 10, 12 ],
      "sha256" => sha
    )
  end

  it "refuses to build a final manifest from a non-final draft URL" do
    extracted = described_class.extract_from_pages(synthetic_pages, target_year: 2027)

    expect do
      described_class.build_final_manifest(
        draft_manifest,
        extracted,
        url: "https://www.irs.gov/pub/irs-dft/p15t--dft.pdf",
        sha256: "c" * 64
      )
    end.to raise_error(ArgumentError, /official final IRS Pub 15-T PDF URL/)
  end
end
