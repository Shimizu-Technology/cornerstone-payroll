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

    it "drops all-zero Lines 6-7 placeholders before the opt-in and keeps explicit zeros once opted in" do
      placeholders = calculate(lines: {
        "line_6_fit_wages" => line("0.00", "0"),
        "line_7_fit_withheld" => { "corrected" => "", "previously_reported" => "" },
        "line_8_ss_wages" => line("1100", "1000")
      })
      expect(placeholders).to be_valid
      expect(placeholders.lines.keys).to eq(%w[line_8_ss_wages])

      opted_in = calculate(includes_us_fit_withholding: true, lines: {
        "line_6_fit_wages" => line("0", "0"), "line_7_fit_withheld" => line("100", "0")
      })
      expect(opted_in.lines.keys).to eq(%w[line_6_fit_wages line_7_fit_withheld])
      expect(calculate(lines: { "line_7_fit_withheld" => line("100", "0") }).errors.join).to include("Line 7", "opt in")
    end

    it "refuses the Lines 6-7 opt-in and any Line 6 or 7 amount for a Form 941-SS original" do
      opted_in = calculate(original_form_variant: "941_ss", includes_us_fit_withholding: true,
        lines: { "line_8_ss_wages" => line("1100", "1000") })
      expect(opted_in.errors).to include(described_class::FORM_941SS_FIT_MESSAGE)

      amount = calculate(original_form_variant: "941_ss", lines: { "line_6_fit_wages" => line("500", "0"),
        "line_8_ss_wages" => line("1100", "1000") })
      expect(amount.errors.join).to include("Line 6: Form 941-X Lines 6-7 do not apply to a Form 941-SS original")

      placeholder = calculate(original_form_variant: "941_ss", lines: { "line_7_fit_withheld" => line("0", "0"),
        "line_8_ss_wages" => line("1100", "1000") })
      expect(placeholder).to be_valid
      expect(calculate(original_form_variant: "941", includes_us_fit_withholding: true,
        lines: { "line_7_fit_withheld" => line("100", "0") })).to be_valid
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
    let(:decrease) { { process_type: "overreported_adjustment", overreporting_recovery_kind: "paid_refund_or_credit" } }

    it "computes both-shares, employer-only, and mixed Social Security and Medicare decreases exactly" do
      result = calculate(**decrease, lines: {
        "line_8_ss_wages" => line("10000.00", "10333.33"),
        "line_11_ss_tips" => line("100.00", "200.01", share_split: "employer_only"),
        "line_12_medicare_wages_tips" => line("10000.00", "10333.33", share_split: "mixed",
          employee_share_wage_delta: "-100.00", employer_share_wage_delta: "-333.33")
      })

      expect(result).to be_valid
      expect(result.lines["line_8_ss_wages"]["tax_correction"]).to eq("-41.33")   # -333.33 * 0.124 = -41.33292
      expect(result.lines["line_11_ss_tips"]["tax_correction"]).to eq("-6.20")    # -100.01 * 0.062 = -6.20062
      expect(result.lines["line_12_medicare_wages_tips"]["tax_correction"]).to eq("-6.28") # (-100 - 333.33) * 0.0145
      expect(result.totals["line_23_total_tax_correction"]).to eq(BigDecimal("-53.81"))
      expect(result.line_values["totals"]).to eq("line_23_total_tax_correction" => "-53.81", "line_27_total_tax_correction" => "-53.81")
    end

    it "rounds half-up to cents" do
      result = calculate(**decrease, lines: { "line_12_medicare_wages_tips" => line("0", "100.50", share_split: "employer_only") })
      expect(result.lines["line_12_medicare_wages_tips"]["tax_correction"]).to eq("-1.46") # -1.45725
    end

    it "refuses Employer only and Mixed on underreported increases unless IRC 3509 routes the form to CPA review" do
      %w[line_8_ss_wages line_11_ss_tips line_12_medicare_wages_tips].each do |key|
        employer_only = calculate(lines: { key => line("1100", "1000", share_split: "employer_only") })
        expect(employer_only.errors.join).to include("apply only to overreported decreases", "choose Both shares"), key
        mixed = calculate(lines: { key => line("1100", "1000", share_split: "mixed",
          employee_share_wage_delta: "100", employer_share_wage_delta: "100") })
        expect(mixed.errors.join).to include("apply only to overreported decreases"), key
      end
      expect(calculate(lines: { "line_8_ss_wages" => line("1100", "1000", share_split: "employer_only") }).errors.join)
        .to include("(12.4%)")
      expect(calculate(lines: { "line_12_medicare_wages_tips" => line("1100", "1000", share_split: "employer_only") }).errors.join)
        .to include("(2.9%)")

      both = calculate(lines: { "line_8_ss_wages" => line("1100", "1000") })
      expect(both.lines["line_8_ss_wages"]["tax_correction"]).to eq("12.40")

      section_3509 = calculate(irc_3509_applicable: true, lines: { "line_8_ss_wages" => line("1100", "1000", share_split: "employer_only") })
      expect(section_3509).to be_valid
      expect(section_3509.cpa_review_reasons.join).to include("3509")
    end

    it "requires the employer share to cover the entire overreported decrease on a mixed split" do
      mixed = ->(employee, employer) do
        calculate(**decrease, lines: { "line_8_ss_wages" => line("900", "1000", share_split: "mixed",
          employee_share_wage_delta: employee, employer_share_wage_delta: employer) })
      end

      employee_only = mixed.call("-100", "0")
      expect(employee_only).not_to be_valid
      expect(employee_only.errors.join).to include("employer-share amount must equal the full Column 3 difference (-100.00)",
        "employer share covers the entire decrease")

      partial_employer = mixed.call("-100", "-60")
      expect(partial_employer.errors.join).to include("employer-share amount must equal the full Column 3 difference")

      too_large = mixed.call("-150", "-100")
      expect(too_large.errors.join).to include("employee-share amount must be between -100.00 and 0.00")

      wrong_way = mixed.call("50", "-100")
      expect(wrong_way.errors.join).to include("employee-share amount must be between -100.00 and 0.00")

      partial_employee = mixed.call("-40", "-100")
      expect(partial_employee).to be_valid
      # (-40 x 6.2%) + (-100 x 6.2%) = -2.48 + -6.20
      expect(partial_employee.lines["line_8_ss_wages"]).to include("tax_correction" => "-8.68",
        "employee_share_wage_delta" => "-40.00", "employer_share_wage_delta" => "-100.00")
      expect(mixed.call("0", "-100")).to be_valid
      expect(mixed.call("-100", "-100").lines["line_8_ss_wages"]["tax_correction"]).to eq("-12.40")

      missing = calculate(**decrease, lines: { "line_8_ss_wages" => line("900", "1000", share_split: "mixed") })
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

    it "refuses Lines 9-10 before Q2 2020, since they cover leave taken after March 31, 2020" do
      q1_2020 = calculate(tax_year: 2020, quarter: 1, lines: { "line_9_qualified_sick_leave" => line("1000", "0") })
      expect(q1_2020).not_to be_valid
      expect(q1_2020.errors.join).to include("Line 9", "after March 31, 2020", "Q1 2020")

      pre_2020 = calculate(tax_year: 2019, quarter: 4, lines: { "line_10_qualified_family_leave" => line("1000", "0") })
      expect(pre_2020.errors.join).to include("Line 10", "Q4 2019")

      q2_2020 = calculate(tax_year: 2020, quarter: 2, lines: { "line_9_qualified_sick_leave" => line("1000", "0") })
      expect(q2_2020).to be_valid
      expect(q2_2020.lines["line_9_qualified_sick_leave"]["tax_correction"]).to eq("62.00")
    end
  end

  describe "blank Column 1" do
    let(:decrease) { { process_type: "overreported_adjustment", overreporting_recovery_kind: "paid_refund_or_credit" } }

    it "refuses a blank or omitted Column 1 instead of saving a full reduction to $0.00" do
      [ line("", "1000"), line("   ", "1000"), { "previously_reported" => "1000" } ].each do |input|
        result = calculate(**decrease, lines: { "line_8_ss_wages" => input })
        expect(result).not_to be_valid, input.inspect
        expect(result.errors.join).to include("Line 8: enter Column 1 (Corrected). Enter 0.00 if the corrected amount is zero.")
        expect(result.lines).to be_empty
      end

      explicit_zero = calculate(**decrease, lines: { "line_8_ss_wages" => line("0.00", "1000") })
      expect(explicit_zero).to be_valid
      expect(explicit_zero.total_tax_correction).to eq(BigDecimal("-124.00"))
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

    it "requires the unpaid assessment reference for an abatement Claim" do
      blocked = calculate(process_type: "overreported_claim", overreporting_recovery_kind: "unpaid_abatement", lines: overreported_lines)
      expect(blocked).to be_valid
      expect(blocked.readiness_blockers.join).to include("unpaid assessment reference")

      ready = calculate(process_type: "overreported_claim", overreporting_recovery_kind: "unpaid_abatement",
        unpaid_assessment_reference: "CP-REF-1", lines: overreported_lines)
      expect(ready).to be_valid
      expect(ready.readiness_blockers).to be_empty
    end

    it "refuses unpaid abatement on the Adjustment process (Part 1 Line 1 does not abate assessed tax)" do
      result = calculate(process_type: "overreported_adjustment", overreporting_recovery_kind: "unpaid_abatement",
        unpaid_assessment_reference: "CP-REF-1", lines: overreported_lines)
      expect(result.errors.join).to include("Claim process (Part 1 Line 2)", "Choose Overreported (Claim)")
    end

    it "keeps Claim withholding eligibility on an abatement Claim" do
      result = calculate(process_type: "overreported_claim", overreporting_recovery_kind: "unpaid_abatement",
        unpaid_assessment_reference: "CP-REF-1", lines: { "line_13_additional_medicare_wages" => line("10000", "20000") })
      expect(result.errors.join).to include("cannot recover Additional Medicare Tax")
    end

    it "routes mixed or uncertain recovery to CPA review" do
      result = calculate(process_type: "overreported_claim", overreporting_recovery_kind: "mixed_or_uncertain", lines: overreported_lines)
      expect(result.cpa_review_reasons.join).to include("mixed or uncertain")
    end
  end

  describe "IRS Part 1 process for $0.00 Line 27" do
    let(:wage_only_decrease) do
      { "line_13_additional_medicare_wages" => line("20000", "21000", additional_medicare_wage_only: true) }
    end

    it "refuses a Claim whose Line 27 is not negative" do
      result = calculate(tax_year: 2025, process_type: "overreported_claim", overreporting_recovery_kind: "paid_refund_or_credit",
        lines: wage_only_decrease)
      expect(result.errors.join).to include("Claim (Part 1 Line 2) needs a negative Line 27", "as an Adjustment")
    end

    it "files a prior-year Line 13 wage-only decrease as an overreported Adjustment with $0.00 Line 27" do
      result = calculate(tax_year: 2025, process_type: "overreported_adjustment", overreporting_recovery_kind: "paid_refund_or_credit",
        lines: wage_only_decrease)
      expect(result).to be_valid
      expect(result.total_tax_correction).to eq(BigDecimal("0"))
      expect(result.cpa_review_reasons).to be_empty
    end

    it "files a prior-year Line 13 wage-only increase as underreported, not overreported" do
      increase = { "line_13_additional_medicare_wages" => line("21000", "20000", additional_medicare_wage_only: true) }
      expect(calculate(tax_year: 2025, lines: increase)).to be_valid
      expect(calculate(tax_year: 2025, process_type: "overreported_adjustment", overreporting_recovery_kind: "paid_refund_or_credit",
        lines: increase).errors.join).to include("wage-only increase files as Underreported")
      expect(calculate(tax_year: 2025, lines: wage_only_decrease).errors.join).to include("wage-only decrease files as Overreported")
    end

    it "files a 1-cent wage change whose tax rounds to $0.00 as an Adjustment in the wage direction" do
      increase = { "line_8_ss_wages" => line("1000.01", "1000.00") } # 0.01 * 12.4% rounds to $0.00
      decrease = { "line_8_ss_wages" => line("1000.00", "1000.01") }

      underreported = calculate(lines: increase)
      expect(underreported).to be_valid
      expect(underreported.lines["line_8_ss_wages"]).to include("difference" => "0.01", "tax_correction" => "0.00")
      expect(underreported.total_tax_correction).to eq(BigDecimal("0"))

      overreported = calculate(process_type: "overreported_adjustment", lines: decrease)
      expect(overreported).to be_valid
      expect(overreported.readiness_blockers).to be_empty

      expect(calculate(lines: decrease).errors.join).to include("Line 8: a wage change with $0.00 tax decrease files as Overreported")
      expect(calculate(process_type: "overreported_adjustment", lines: increase).errors.join)
        .to include("Line 8: a wage change with $0.00 tax increase files as Underreported")
      expect(calculate(process_type: "overreported_claim", overreporting_recovery_kind: "paid_refund_or_credit", lines: decrease)
        .errors.join).to include("Claim (Part 1 Line 2) needs a negative Line 27")

      fit_wages_only = calculate(includes_us_fit_withholding: true, lines: { "line_6_fit_wages" => line("5000", "4000") })
      expect(fit_wages_only).to be_valid
    end

    it "allows a prior-year Line 13 wage-only decrease beside an underreported tax increase" do
      result = calculate(tax_year: 2025, lines: {
        "line_8_ss_wages" => line("1100", "1000"),
        "line_13_additional_medicare_wages" => line("20000", "20100", additional_medicare_wage_only: true)
      })

      expect(result).to be_valid
      expect(result.lines["line_13_additional_medicare_wages"]).to include("difference" => "-100.00", "tax_correction" => "0.00")
      expect(result.total_tax_correction).to eq(BigDecimal("12.40"))
      expect(calculate(tax_year: 2025, lines: { "line_12_medicare_wages_tips" => line("1100", "1000"),
        "line_8_ss_wages" => line("900", "1000") }).errors.join).to include("cannot include tax decreases")
    end

    it "needs no recovery kind for a $0.00 Adjustment but still needs one for a negative Line 27" do
      zero = calculate(tax_year: 2025, process_type: "overreported_adjustment", lines: wage_only_decrease)
      expect(zero).to be_valid
      expect(zero.readiness_blockers).to be_empty

      negative = calculate(process_type: "overreported_adjustment", lines: { "line_8_ss_wages" => line("900", "1000") })
      expect(negative.readiness_blockers.join).to include("recovers paid tax or abates unpaid tax")
      expect(described_class.recovery_not_applicable?("overreported_adjustment", BigDecimal("0"))).to be(true)
      expect(described_class.recovery_not_applicable?("overreported_claim", BigDecimal("0"))).to be(false)
    end
  end

  describe "money parsing and formatting" do
    it "accepts valid comma grouping and refuses malformed or over-precise amounts" do
      expect(described_class.money("1,000.00")).to eq(BigDecimal("1000"))
      expect(described_class.money("1000.00")).to eq(BigDecimal("1000"))
      expect(described_class.money("-1,234,567.8")).to eq(BigDecimal("-1234567.8"))
      %w[100,00 1,00 10,000,00 1.234 .50 1e5 $100 +5 12,3456].each do |raw|
        expect { described_class.money(raw) }.to raise_error(ArgumentError), raw
      end

      result = calculate(lines: { "line_8_ss_wages" => line("100,00", "0") })
      expect(result.errors.join).to include("Line 8: Column 1 must be a dollar amount such as 1,000.00")
    end

    it "checks numeric staff inputs for whole cents and range before rounding" do
      expect(described_class.money(1100.006)).to eq(BigDecimal("1100.01")) # payroll totals still round
      [ 1100.006, -3.141, BigDecimal("0.001"), 999_999_999_999.994, BigDecimal("1000000000000") ].each do |raw|
        expect { described_class.money(raw, strict: true) }.to raise_error(ArgumentError), raw.to_s
      end
      expect(described_class.money(1100.5, strict: true)).to eq(BigDecimal("1100.5"))
      expect(described_class.money(42, strict: true)).to eq(BigDecimal("42"))

      precise = calculate(lines: { "line_8_ss_wages" => { "corrected" => 1100.006, "previously_reported" => 1000 } })
      expect(precise.errors.join).to include("Line 8: Column 1 must be a dollar amount")
      huge = calculate(lines: { "line_8_ss_wages" => { "corrected" => 999_999_999_999.994, "previously_reported" => 0 } })
      expect(huge.errors.join).to include("Line 8: Column 1")
      mixed = calculate(process_type: "overreported_adjustment", lines: { "line_8_ss_wages" => line("900", "1000",
        share_split: "mixed", employee_share_wage_delta: -3.141, employer_share_wage_delta: "-100") })
      expect(mixed.errors.join).to include("employee share must be a dollar amount")
    end

    it "enforces the decimal(14,2) range" do
      expect(described_class.money("999,999,999,999.99")).to eq(BigDecimal("999999999999.99"))
      expect { described_class.money("1000000000000.00") }.to raise_error(ArgumentError, /out of range/)
      expect { described_class.money(BigDecimal("-1000000000000")) }.to raise_error(ArgumentError, /out of range/)

      result = calculate(lines: { "line_8_ss_wages" => line("1,000,000,000,000.00", "0") })
      expect(result.errors.join).to include("up to 999,999,999,999.99")
    end

    it "formats exact decimals without passing through a Float" do
      expect(described_class.format_money(BigDecimal("999999999999.99"))).to eq("999999999999.99")
      expect(described_class.format_money(BigDecimal("9007199254740993.01"))).to eq("9007199254740993.01")
      expect(described_class.format_money(BigDecimal("-0.004"))).to eq("0.00")
      expect(described_class.format_money(BigDecimal("-12.345"))).to eq("-12.35")
      expect(described_class.format_money(5)).to eq("5.00")

      result = calculate(lines: { "line_8_ss_wages" => line("999,999,999,999.99", "999,999,999,000.00") })
      expect(result.lines["line_8_ss_wages"]).to include("corrected" => "999999999999.99", "difference" => "999.99")
    end
  end

  describe "tax years outside the FICA table" do
    it "routes a 2012 Social Security increase to manual CPA review instead of applying 12.4%" do
      result = calculate(tax_year: 2012, lines: { "line_8_ss_wages" => line("1100", "1000") })

      expect(result).to be_valid
      expect(result.cpa_review_reasons).to include(
        "Tax year 2012 is outside the built-in FICA rate/wage-base table and requires manual CPA review"
      )
      expect(calculate(tax_year: 2026, lines: { "line_8_ss_wages" => line("1100", "1000") }).cpa_review_reasons).to be_empty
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

    it "refuses a blank Column 2 instead of treating it as $0.00" do
      expect(calculate(lines: { "line_8_ss_wages" => { "corrected" => "1100" } }).errors.join)
        .to include("Line 8: enter Column 2", "Enter 0.00")
      expect(calculate(lines: { "line_8_ss_wages" => line("1100", "0") })).to be_valid
    end

    it "refuses negative or non-numeric amounts" do
      expect(calculate(lines: { "line_8_ss_wages" => line("-1", "0") }).errors.join).to include("cannot be negative")
      expect(calculate(lines: { "line_8_ss_wages" => line("abc", "0") }).errors.join).to include("dollar amount")
    end
  end
end
