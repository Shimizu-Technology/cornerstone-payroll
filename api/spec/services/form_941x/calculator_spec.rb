# frozen_string_literal: true

require "rails_helper"

RSpec.describe Form941x::Calculator do
  let(:today) { Date.new(2026, 12, 6) }

  def calculate(process_type: "underreported", tax_year: 2026, lines:, **options)
    described_class.new(tax_year: tax_year, process_type: process_type, line_values: lines, today: today, **options).call
  end

  def line(corrected, previously_reported, **extra)
    { "corrected" => corrected, "previously_reported" => previously_reported }.merge(extra.stringify_keys)
  end

  describe "Guam Lines 6-7" do
    it "refuses U.S. income tax lines unless the form opts in, with Guam W-1 guidance" do
      result = calculate(lines: { "line_7_fit_withheld" => line("100.00", "0") })

      expect(result).not_to be_valid
      expect(result.errors.join).to include("Line 7", "Guam W-1")
      expect(calculate(lines: { "line_6_fit_wages" => line("500", "0") }).errors.join).to include("Line 6")
    end

    it "skips Lines 6-7 by default and warns with the Guam W-1 guidance" do
      result = calculate(lines: { "line_8_ss_wages" => line("1000", "900") })

      expect(result).to be_valid
      expect(result.warnings).to include(described_class::GUAM_W1_GUIDANCE)
      expect(result.lines.keys).to eq(%w[line_8_ss_wages])
    end

    it "uses Column 3 as the Line 7 tax correction and Line 6 as information only once opted in" do
      result = calculate(
        includes_us_fit_withholding: true,
        lines: { "line_6_fit_wages" => line("5000", "4000"), "line_7_fit_withheld" => line("650.25", "500") }
      )

      expect(result).to be_valid
      expect(result.lines["line_6_fit_wages"]).to include("difference" => "1000.00", "tax_correction" => "0.00")
      expect(result.lines["line_7_fit_withheld"]).to include("difference" => "150.25", "tax_correction" => "150.25",
        "withholding_error_kind" => "actually_withheld")
      expect(result.total_tax_correction).to eq(BigDecimal("150.25"))
    end
  end

  describe "share splits" do
    it "computes both-shares, employer-only, and mixed Social Security and Medicare corrections exactly" do
      result = calculate(lines: {
        "line_8_ss_wages" => line("10333.33", "10000.00"),
        "line_11_ss_tips" => line("200.01", "100.00", share_split: "employer_only"),
        "line_12_medicare_wages_tips" => line("10333.33", "10000.00", share_split: "mixed",
          employee_share_wage_delta: "100.00", employer_share_wage_delta: "333.33")
      })

      expect(result).to be_valid
      expect(result.lines["line_8_ss_wages"]["tax_correction"]).to eq("41.33")   # 333.33 * 0.124 = 41.33292
      expect(result.lines["line_11_ss_tips"]["tax_correction"]).to eq("6.20")    # 100.01 * 0.062 = 6.20062
      expect(result.lines["line_12_medicare_wages_tips"]["tax_correction"]).to eq("6.28") # (100 + 333.33) * 0.0145
      expect(result.totals["line_23_total_tax_correction"]).to eq(BigDecimal("53.81"))
      expect(result.line_values["totals"]).to eq("line_23_total_tax_correction" => "53.81", "line_27_total_tax_correction" => "53.81")
    end

    it "rounds half-up to cents" do
      result = calculate(lines: { "line_12_medicare_wages_tips" => line("100.50", "0", share_split: "employer_only") })
      expect(result.lines["line_12_medicare_wages_tips"]["tax_correction"]).to eq("1.46") # 1.45725
    end

    it "bounds each mixed share by Column 3 and requires one share to carry the full difference" do
      too_large = calculate(lines: { "line_8_ss_wages" => line("1100", "1000", share_split: "mixed",
        employee_share_wage_delta: "150", employer_share_wage_delta: "100") })
      expect(too_large.errors.join).to include("employee-share amount cannot exceed")

      wrong_way = calculate(process_type: "overreported_adjustment", overreporting_recovery_kind: "paid_refund_or_credit",
        lines: { "line_8_ss_wages" => line("900", "1000", share_split: "mixed",
          employee_share_wage_delta: "50", employer_share_wage_delta: "-100") })
      expect(wrong_way.errors.join).to include("same direction")

      partial = calculate(lines: { "line_8_ss_wages" => line("1100", "1000", share_split: "mixed",
        employee_share_wage_delta: "40", employer_share_wage_delta: "60") })
      expect(partial.errors.join).to include("full Column 3 difference")

      missing = calculate(lines: { "line_8_ss_wages" => line("1100", "1000", share_split: "mixed") })
      expect(missing.errors.join).to include("needs both")
    end

    it "warns when Social Security Column 1 exceeds the year's wage base" do
      result = calculate(lines: { "line_8_ss_wages" => line("190000", "184000") })
      expect(result.warnings.join).to include("social security wage base")
    end

    it "refuses unknown share splits" do
      expect(calculate(lines: { "line_8_ss_wages" => line("10", "0", share_split: "half") }).errors.join).to include("Both shares")
    end
  end

  describe "Lines 9-10 qualified leave" do
    it "computes legacy COVID-era quarters at the employer rate and refuses post-sunset quarters" do
      legacy = calculate(tax_year: 2021, lines: { "line_9_qualified_sick_leave" => line("1000", "0") })
      expect(legacy.lines["line_9_qualified_sick_leave"]["tax_correction"]).to eq("62.00")

      post = calculate(tax_year: 2024, lines: { "line_10_qualified_family_leave" => line("1000", "0") })
      expect(post.errors.join).to include("Line 10", "ended after 2023")
    end
  end

  describe "IRS Part 1 Line 2 Claim eligibility" do
    let(:claim_options) { { process_type: "overreported_claim", overreporting_recovery_kind: "paid_refund_or_credit" } }

    it "blocks a current-year Claim for federal income tax actually withheld" do
      result = calculate(**claim_options, includes_us_fit_withholding: true,
        lines: { "line_7_fit_withheld" => line("400", "500") })
      expect(result.errors.join).to include("Line 7", "cannot recover federal income tax")
    end

    it "blocks a current-year Claim for Additional Medicare Tax actually withheld" do
      result = calculate(**claim_options, lines: { "line_13_additional_medicare_wages" => line("10000", "20000") })
      expect(result.errors.join).to include("Line 13", "Additional Medicare Tax")
    end

    it "allows a Claim for FICA overcollection or administrative reporting errors" do
      fica = calculate(**claim_options, lines: { "line_8_ss_wages" => line("900", "1000") })
      expect(fica).to be_valid
      expect(fica.total_tax_correction).to eq(BigDecimal("-12.40"))

      admin = calculate(**claim_options, includes_us_fit_withholding: true,
        lines: { "line_7_fit_withheld" => line("400", "500", withholding_error_kind: "administrative_error") })
      expect(admin).to be_valid
      expect(admin.cpa_review_reasons).to be_empty
    end
  end

  describe "prior-year withholding rules" do
    it "allows prior-year administrative errors on Lines 7 and 13" do
      result = calculate(tax_year: 2025, process_type: "overreported_adjustment", overreporting_recovery_kind: "paid_refund_or_credit",
        includes_us_fit_withholding: true,
        lines: {
          "line_7_fit_withheld" => line("400", "500", withholding_error_kind: "administrative_error"),
          "line_13_additional_medicare_wages" => line("0", "1000", withholding_error_kind: "administrative_error")
        })
      expect(result).to be_valid
      expect(result.cpa_review_reasons).to be_empty
    end

    it "allows a prior-year non-administrative Additional Medicare wage-only change with a $0.00 tax correction" do
      result = calculate(tax_year: 2025, lines: {
        "line_13_additional_medicare_wages" => line("21000", "20000", additional_medicare_wage_only: true),
        "line_12_medicare_wages_tips" => line("21000", "20000")
      })
      expect(result).to be_valid
      expect(result.lines["line_13_additional_medicare_wages"]).to include("difference" => "1000.00", "tax_correction" => "0.00")
      expect(result.cpa_review_reasons).to be_empty
    end

    it "refuses wage-only on current-year or administrative-error Line 13" do
      current = calculate(lines: { "line_13_additional_medicare_wages" => line("21000", "20000", additional_medicare_wage_only: true) })
      expect(current.errors.join).to include("prior-year errors")
    end

    it "routes prior-year actually-withheld corrections and IRC 3509 cases to manual CPA review" do
      withheld = calculate(tax_year: 2025, lines: { "line_13_additional_medicare_wages" => line("21000", "20000") })
      expect(withheld).to be_valid
      expect(withheld.cpa_review_reasons.join).to include("Line 13", "manual CPA review")

      section_3509 = calculate(irc_3509_applicable: true, lines: { "line_8_ss_wages" => line("1100", "1000") })
      expect(section_3509.cpa_review_reasons.join).to include("3509")
    end
  end

  describe "recovery kind" do
    let(:overreported_lines) { { "line_8_ss_wages" => line("900", "1000") } }

    it "requires a recovery kind for overreported forms" do
      result = calculate(process_type: "overreported_adjustment", lines: overreported_lines)
      expect(result).to be_valid
      expect(result.readiness_blockers.join).to include("recovers paid tax or abates unpaid tax")
    end

    it "requires the unpaid assessment reference for an abatement" do
      blocked = calculate(process_type: "overreported_adjustment", overreporting_recovery_kind: "unpaid_abatement", lines: overreported_lines)
      expect(blocked.readiness_blockers.join).to include("unpaid assessment reference")

      ready = calculate(process_type: "overreported_adjustment", overreporting_recovery_kind: "unpaid_abatement",
        unpaid_assessment_reference: "CP-REF-1", lines: overreported_lines)
      expect(ready.readiness_blockers).to be_empty
    end

    it "routes mixed or uncertain recovery to CPA review" do
      result = calculate(process_type: "overreported_claim", overreporting_recovery_kind: "mixed_or_uncertain", lines: overreported_lines)
      expect(result.cpa_review_reasons.join).to include("mixed or uncertain")
    end
  end

  describe "form-level refusals" do
    it "refuses no-op forms" do
      result = calculate(lines: { "line_8_ss_wages" => line("1000", "1000") })
      expect(result.errors.join).to include("changes nothing")
    end

    it "refuses unsplit mixed increases and decreases on a single form" do
      mixed = {
        "line_8_ss_wages" => line("1100", "1000"),
        "line_12_medicare_wages_tips" => line("900", "1000")
      }
      expect(calculate(lines: mixed).errors.join).to include("cannot include tax decreases", "paired Adjustment and Claim")
      expect(calculate(process_type: "overreported_claim", overreporting_recovery_kind: "paid_refund_or_credit", lines: mixed)
        .errors.join).to include("cannot include tax increases")
    end

    it "refuses negative or non-numeric amounts" do
      expect(calculate(lines: { "line_8_ss_wages" => line("-1", "0") }).errors.join).to include("cannot be negative")
      expect(calculate(lines: { "line_8_ss_wages" => line("abc", "0") }).errors.join).to include("dollar amount")
    end
  end
end
