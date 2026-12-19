# frozen_string_literal: true

require "rails_helper"

RSpec.describe Form941x::StatuteEngine do
  def evaluate(**overrides)
    filing_date = overrides.key?(:expected_filing_date) ? overrides[:expected_filing_date] : Date.new(2027, 6, 1)
    defaults = {
      tax_year: 2026,
      quarter: 3,
      process_type: "overreported_claim",
      overreporting_recovery_kind: "paid_refund_or_credit",
      total_tax_correction: BigDecimal("-500"),
      original_filed_on: Date.new(2026, 10, 30),
      expected_filing_date: filing_date,
      today: filing_date || Date.new(2027, 6, 1),
      overpayment_paid_on: Date.new(2026, 10, 15)
    }
    described_class.new(**defaults.merge(overrides)).call
  end

  def electronic_proof(date)
    { "proof_type" => "electronic_submission_timestamp", "postmark_date" => date.iso8601,
      "carrier_or_channel" => "IRS MeF", "tracking_or_receipt_reference" => "SUBMISSION-0001" }
  end

  def consent(**overrides)
    {
      has_statute_consent_agreement: true,
      statute_extension_authority: "Signed consent to extend the time to assess employment tax",
      statute_extension_document_present: true,
      consent_executed_on: Date.new(2027, 6, 1),
      consent_assessment_expires_on: Date.new(2031, 4, 15),
      consent_refund_expires_on: Date.new(2031, 10, 15),
      statute_extension_recoverable_cap: BigDecimal("300")
    }.merge(overrides)
  end

  describe "26 USC 6513(c) deemed dates" do
    it "fixes the deemed filing and early-payment date at April 15 and shifts only the expirations" do
      # April 15, 2028 is a Saturday: the deemed date never moves to April 18 before adding years.
      result = evaluate(tax_year: 2027, quarter: 1, original_filed_on: Date.new(2027, 4, 30),
        overpayment_paid_on: Date.new(2027, 4, 10), expected_filing_date: Date.new(2029, 1, 10))

      expect(result.deemed_filing_date).to eq(Date.new(2028, 4, 15))
      expect(result.base_filing_date).to eq(Date.new(2028, 4, 15))
      expect(result.base_payment_date).to eq(Date.new(2028, 4, 15))
      expect(result.three_year_expires_on).to eq(Date.new(2031, 4, 15))
      expect(result.two_year_payment_expires_on).to eq(Date.new(2030, 4, 15))
      expect(result.refund_statute_expires_on).to eq(Date.new(2031, 4, 15))
      expect(result.assessment_statute_expires_on).to eq(Date.new(2031, 4, 15))
    end

    it "uses the actual dates for a late original return and a late payment" do
      result = evaluate(tax_year: 2024, quarter: 2, original_filed_on: Date.new(2026, 6, 10),
        overpayment_paid_on: Date.new(2026, 7, 1), expected_filing_date: Date.new(2027, 6, 1))

      expect(result.base_filing_date).to eq(Date.new(2026, 6, 10))
      expect(result.three_year_expires_on).to eq(Date.new(2029, 6, 11)) # June 10, 2029 is a Sunday
      expect(result.two_year_payment_expires_on).to eq(Date.new(2028, 7, 3)) # July 1, 2028 is a Saturday
    end

    it "takes February 28 for a leap-day filing and then applies weekend relief" do
      result = evaluate(tax_year: 2022, quarter: 4, original_filed_on: Date.new(2024, 2, 29),
        expected_filing_date: Date.new(2026, 12, 10))

      expect(result.three_year_expires_on).to eq(Date.new(2027, 3, 1)) # February 28, 2027 is a Sunday
    end

    it "blocks when the original filing date is unknown" do
      result = evaluate(original_filed_on: nil)

      expect(result.three_year_expires_on).to eq(Date.new(2030, 4, 15))
      expect(result.blocking_reasons.join).to include("Record when the original Form 941 was filed")
    end
  end

  describe "Rev. Rul. 66-118 holiday lookback" do
    let(:proof_2028) { electronic_proof(Date.new(2028, 4, 18)) }

    it "keeps a 2024 return's April 15, 2025 payment in the cap when the Claim is filed on April 18, 2028" do
      result = evaluate(tax_year: 2024, quarter: 4, original_filed_on: Date.new(2025, 1, 31),
        overpayment_paid_on: Date.new(2025, 1, 31), lookback_eligible_payment_total: BigDecimal("500"),
        expected_filing_date: Date.new(2028, 4, 18), postmark_proof: proof_2028)

      expect(result.three_year_expires_on).to eq(Date.new(2028, 4, 18))
      expect(result.refund_statute_expired).to be(false)
      expect(result.remaining_refund_days).to eq(0)
      expect(result.governing_cap_basis).to eq("section_6511b2_three_year_lookback")
      # A naive April 18, 2028 minus 3 years (April 18, 2025) would drop the deemed April 15, 2025 payment.
      expect(result.lookback_start_date).to eq(Date.new(2025, 4, 15))
      expect(result.holiday_lookback_applied).to be(true)
      expect(result.recoverable_cap).to eq(BigDecimal("500"))
      expect(result.cap_exceeded).to be(false)
      expect(result.section_7502_proof_required).to be(true)
      expect(result.section_7502_proof_valid).to be(true)
      expect(result.blocking_reasons).to be_empty
    end

    it "is expired one business day later" do
      result = evaluate(tax_year: 2024, quarter: 4, original_filed_on: Date.new(2025, 1, 31),
        overpayment_paid_on: Date.new(2025, 1, 31), expected_filing_date: Date.new(2028, 4, 19))

      expect(result.refund_statute_expired).to be(true)
      expect(result.governing_cap_basis).to eq("expired")
      expect(result.recoverable_cap).to eq(BigDecimal("0"))
      expect(result.blocking_reasons.join).to include("expired on 2028-04-18")
    end

    it "requires 7502 proof for a filing on the shifted deadline" do
      result = evaluate(tax_year: 2024, quarter: 4, original_filed_on: Date.new(2025, 1, 31),
        overpayment_paid_on: Date.new(2025, 1, 31), expected_filing_date: Date.new(2028, 4, 18))

      expect(result.section_7502_proof_required).to be(true)
      expect(result.section_7502_proof_valid).to be(false)
      expect(result.blocking_reasons.join).to include("7503-shifted 3-year deadline")
    end

    it "keeps a 2025 return timely on April 17, 2029" do
      result = evaluate(tax_year: 2025, quarter: 4, original_filed_on: Date.new(2026, 1, 30),
        overpayment_paid_on: Date.new(2026, 1, 15), lookback_eligible_payment_total: BigDecimal("500"),
        expected_filing_date: Date.new(2029, 4, 17),
        postmark_proof: electronic_proof(Date.new(2029, 4, 17)))

      expect(result.three_year_expires_on).to eq(Date.new(2029, 4, 17))
      expect(result.refund_statute_expired).to be(false)
      expect(result.lookback_start_date).to eq(Date.new(2026, 4, 15))
      expect(result.holiday_lookback_applied).to be(true)
      expect(result.recoverable_cap).to eq(BigDecimal("500"))
      expect(result.blocking_reasons).to be_empty
    end

    it "does not shift April 15, 2030, so a 2026 return is timely that day and expired the next" do
      timely = evaluate(tax_year: 2026, quarter: 4, original_filed_on: Date.new(2027, 1, 29),
        overpayment_paid_on: Date.new(2027, 1, 15), lookback_eligible_payment_total: BigDecimal("500"),
        expected_filing_date: Date.new(2030, 4, 15))
      late = evaluate(tax_year: 2026, quarter: 4, original_filed_on: Date.new(2027, 1, 29),
        overpayment_paid_on: Date.new(2027, 1, 15), lookback_eligible_payment_total: BigDecimal("500"),
        expected_filing_date: Date.new(2030, 4, 16))

      expect(timely.three_year_expires_on).to eq(Date.new(2030, 4, 15))
      expect(timely.holiday_lookback_applied).to be(false)
      expect(timely.section_7502_proof_required).to be(false)
      expect(timely.lookback_start_date).to eq(Date.new(2027, 4, 15))
      expect(timely.recoverable_cap).to eq(BigDecimal("500"))
      expect(late.refund_statute_expired).to be(true)
    end

    it "keeps the payment anchoring a shifted 2-year deadline in the 2-year lookback" do
      # Paid July 1, 2026; July 1, 2028 is a Saturday, so the 2-year deadline is Monday, July 3, 2028.
      result = evaluate(tax_year: 2024, quarter: 1, original_filed_on: Date.new(2024, 4, 30),
        overpayment_paid_on: Date.new(2026, 7, 1), lookback_eligible_payment_total: BigDecimal("500"),
        expected_filing_date: Date.new(2028, 7, 3),
        postmark_proof: electronic_proof(Date.new(2028, 7, 3)))

      expect(result.three_year_expires_on).to eq(Date.new(2028, 4, 18))
      expect(result.two_year_payment_expires_on).to eq(Date.new(2028, 7, 3))
      expect(result.governing_cap_basis).to eq("section_6511b2_two_year_lookback")
      expect(result.lookback_start_date).to eq(Date.new(2026, 7, 1))
      expect(result.holiday_lookback_applied).to be(true)
      expect(result.recoverable_cap).to eq(BigDecimal("500"))
      expect(result.blocking_reasons).to be_empty
    end
  end

  describe "90-day Adjustment gate on the controlling refund statute" do
    # 2026 Q4, timely original and payment: refund statute is Monday, April 15, 2030.
    def gate(days_left, **overrides)
      evaluate(tax_year: 2026, quarter: 4, original_filed_on: Date.new(2027, 1, 29), overpayment_paid_on: Date.new(2027, 1, 15),
        lookback_eligible_payment_total: BigDecimal("500"),
        expected_filing_date: Date.new(2030, 4, 15) - days_left, process_type: "overreported_adjustment", **overrides)
    end

    it "allows the Adjustment with 91 days left" do
      result = gate(91)

      expect(result.remaining_refund_days).to eq(91)
      expect(result.adjustment_blocked_90_day).to be(false)
      expect(result.adjustment_blocking_reasons).to be_empty
    end

    [ 90, 89 ].each do |days|
      it "blocks the Adjustment and requires a Claim with #{days} days left" do
        result = gate(days)

        expect(result.remaining_refund_days).to eq(days)
        expect(result.adjustment_blocked_90_day).to be(true)
        expect(result.refund_statute_expired).to be(false)
        expect(result.adjustment_blocking_reasons.join).to include("Only #{days} days remain", "file an overreported Claim instead")
        expect(result.blocking_reasons).to be_empty
      end
    end

    it "keeps a Claim timely on the final day while the Adjustment stays blocked" do
      adjustment = gate(0)
      claim = gate(0, process_type: "overreported_claim")

      expect(adjustment.adjustment_blocking_reasons.join).to include("Only 0 days remain")
      expect(claim.refund_statute_expired).to be(false)
      expect(claim.blocking_reasons).to be_empty
      expect(claim.warnings.join).to include("Claim required: 0 days remain")
    end

    it "blocks both processes one day after expiration" do
      adjustment = gate(-1)
      claim = gate(-1, process_type: "overreported_claim")

      expect(adjustment.remaining_refund_days).to eq(-1)
      expect(adjustment.refund_statute_expired).to be(true)
      expect(adjustment.adjustment_blocking_reasons.join).to include("expired on 2030-04-15")
      expect(claim.blocking_reasons.join).to include("Neither an Adjustment nor a Claim can recover it")
    end

    it "surfaces the dual block when the Claim is also barred" do
      bar = "Line 13: a Claim (Part 1 Line 2) cannot recover Additional Medicare Tax actually withheld from employees."
      result = gate(45, claim_bar_errors: [ bar ])

      expect(result.adjustment_blocking_reasons.join).to include("Only 45 days remain", "Claim process is also blocked", bar)
    end

    it "measures from a later 2-year payment deadline when the 3-year clock is inside 90 days" do
      # Paid June 1, 2029; June 1, 2031 is a Sunday, so the 2-year deadline is Monday, June 2, 2031.
      result = gate(45, overpayment_paid_on: Date.new(2029, 6, 1), today: Date.new(2030, 3, 1))

      expect(result.three_year_expires_on).to eq(Date.new(2030, 4, 15))
      expect(result.two_year_payment_expires_on).to eq(Date.new(2031, 6, 2))
      expect(result.refund_statute_expires_on).to eq(Date.new(2031, 6, 2))
      expect(result.remaining_refund_days).to be > 90
      expect(result.adjustment_blocking_reasons).to be_empty
    end

    it "keeps an expired 3-year clock timely under the 2-year payment clock with its 2-year lookback" do
      result = gate(-47, overpayment_paid_on: Date.new(2029, 6, 1), lookback_eligible_payment_total: BigDecimal("400"))

      expect(result.effective_filing_date).to eq(Date.new(2030, 6, 1))
      expect(result.refund_statute_expired).to be(false)
      expect(result.governing_cap_basis).to eq("section_6511b2_two_year_lookback")
      expect(result.lookback_start_date).to eq(Date.new(2028, 6, 1))
      expect(result.recoverable_cap).to eq(BigDecimal("400"))
      expect(result.cap_exceeded).to be(true)
      expect(result.blocking_reasons.join).to include("$500.00, more than the $400.00 recoverable under the section 6511(b)(2) 2-year lookback")
    end

    it "measures from an active section 6511(c) consent that runs past 90 days" do
      result = gate(45, **consent(consent_executed_on: Date.new(2029, 12, 1), statute_extension_recoverable_cap: BigDecimal("500")))

      expect(result.consent_active).to be(true)
      expect(result.refund_statute_expires_on).to eq(Date.new(2031, 10, 15))
      expect(result.assessment_statute_expires_on).to eq(Date.new(2031, 4, 15))
      expect(result.adjustment_blocking_reasons).to be_empty
    end
  end

  describe "J1.2(a) rolling late-filed original" do
    it "blocks the Adjustment and caps the Claim at the verified in-window payment" do
      today = Date.new(2026, 12, 10)
      # Original filed late 3 years minus 45 days before today; payment 2 years minus 45 days before today.
      original_filed_on = (today << 36) + 45
      paid_on = (today << 24) + 45
      result = evaluate(tax_year: 2022, quarter: 4, process_type: "overreported_claim", total_tax_correction: BigDecimal("-124"),
        original_filed_on: original_filed_on, overpayment_paid_on: paid_on, lookback_eligible_payment_total: BigDecimal("124"),
        expected_filing_date: nil, today: today)

      expect(result.effective_filing_date).to eq(today)
      expect(result.filing_date_basis).to eq("current_chst_date")
      expect(result.three_year_expires_on).to eq(Date.new(2027, 1, 25))
      expect(result.two_year_payment_expires_on).to eq(Date.new(2027, 1, 25))
      expect(result.remaining_refund_days).to eq(46)
      expect(result.adjustment_blocked_90_day).to be(true)
      expect(result.adjustment_blocking_reasons.join).to include("Only 46 days remain")
      expect(result.governing_cap_basis).to eq("section_6511b2_three_year_lookback")
      expect(result.recoverable_cap).to eq(BigDecimal("124"))
      expect(result.cap_exceeded).to be(false)
      expect(result.blocking_reasons).to be_empty
    end
  end

  describe "refund cap" do
    it "excludes tax paid on time from the 3-year lookback of a late-filed return" do
      result = evaluate(tax_year: 2022, quarter: 4, original_filed_on: Date.new(2025, 1, 2), overpayment_paid_on: Date.new(2023, 1, 31),
        expected_filing_date: Date.new(2027, 12, 1))

      expect(result.lookback_start_date).to eq(Date.new(2024, 12, 1))
      expect(result.recoverable_cap).to eq(BigDecimal("0"))
      expect(result.cap_exceeded).to be(true)
    end

    it "needs a payment date and verified in-window total" do
      result = evaluate(overpayment_paid_on: nil)

      expect(result.recoverable_cap).to be_nil
      expect(result.blocking_reasons.join).to include("Enter the date the overpaid tax was paid")
    end

    it "leaves recoverable_cap nil and blocks when lookback_eligible_payment_total is omitted on a paid-tax Claim" do
      result = evaluate(tax_year: 2026, quarter: 3, original_filed_on: Date.new(2026, 10, 30),
        overpayment_paid_on: Date.new(2026, 10, 15), lookback_eligible_payment_total: nil,
        expected_filing_date: Date.new(2027, 6, 1))

      expect(result.governing_cap_basis).to eq("section_6511b2_three_year_lookback")
      expect(result.recoverable_cap).to be_nil
      expect(result.cap_exceeded).to be(false)
      expect(result.blocking_reasons.join).to include(
        "Enter the verified lookback-eligible tax payment total paid within the §6511(b)(2) lookback window"
      )
    end

    it "blocks and excludes a payment made after the effective filing date from both the 2-year clock and cap" do
      proof = { "relies_on_section_7502" => true, "proof_type" => "certified_registered_mail", "postmark_date" => "2026-11-20",
                "carrier_or_channel" => "USPS Certified Mail", "tracking_or_receipt_reference" => "TRACK-POST-01" }
      result = evaluate(tax_year: 2026, quarter: 3, original_filed_on: Date.new(2026, 10, 30),
        overpayment_paid_on: Date.new(2026, 12, 1), lookback_eligible_payment_total: BigDecimal("500"),
        expected_filing_date: nil, today: Date.new(2026, 12, 6), postmark_proof: proof)

      expect(result.effective_filing_date).to eq(Date.new(2026, 11, 20))
      expect(result.two_year_payment_expires_on).to be_nil
      expect(result.recoverable_cap).to eq(BigDecimal("0"))
      expect(result.cap_exceeded).to be(true)
      expect(result.blocking_reasons.join).to include(
        "Overpayment payment date (2026-12-01) cannot be after the effective filing date (2026-11-20)."
      )
    end

    it "routes payments that straddle the lookback start to CPA review" do
      result = evaluate(postmark_proof: { "multi_payment_partial_lookback" => true })

      expect(result.manual_cpa_review_required).to be(true)
      expect(result.manual_cpa_review_reasons.join).to include("straddle the lookback start")
    end
  end

  describe "unpaid abatement and uncertain recovery" do
    it "excludes unpaid abatement from the refund statute, 90-day gate, and paid-tax cap" do
      result = evaluate(tax_year: 2015, quarter: 1, original_filed_on: Date.new(2015, 4, 30), overreporting_recovery_kind: "unpaid_abatement",
        overpayment_paid_on: nil)

      expect(result.unpaid_abatement_exempt).to be(true)
      expect(result.refund_statute_expires_on).to be_nil
      expect(result.refund_statute_expired).to be_nil
      expect(result.governing_cap_basis).to eq("unpaid_abatement_not_applicable")
      expect(result.recoverable_cap).to be_nil
      expect(result.blocking_reasons).to be_empty
    end

    it "does not require section 7502 proof for unpaid abatement filed on the 7503-shifted 3-year refund deadline" do
      abatement = evaluate(tax_year: 2024, quarter: 4, original_filed_on: Date.new(2025, 1, 31),
        overreporting_recovery_kind: "unpaid_abatement", overpayment_paid_on: nil,
        expected_filing_date: Date.new(2028, 4, 18))

      expect(abatement.three_year_expires_on).to eq(Date.new(2028, 4, 18))
      expect(abatement.section_7502_proof_required).to be(false)
      expect(abatement.blocking_reasons).to be_empty

      # Paid recovery with a later 2-year clock still depends on section 7503 for the 3-year lookback on 2028-04-18.
      paid_with_later_two_year = evaluate(tax_year: 2024, quarter: 4, original_filed_on: Date.new(2025, 1, 31),
        overpayment_paid_on: Date.new(2027, 6, 1), lookback_eligible_payment_total: BigDecimal("500"),
        expected_filing_date: Date.new(2028, 4, 18))

      expect(paid_with_later_two_year.two_year_payment_expires_on).to eq(Date.new(2029, 6, 1))
      expect(paid_with_later_two_year.section_7502_proof_required).to be(true)
      expect(paid_with_later_two_year.blocking_reasons.join).to include("7503-shifted 3-year deadline")
    end

    it "routes mixed or uncertain recovery to CPA review" do
      result = evaluate(overreporting_recovery_kind: "mixed_or_uncertain")

      expect(result.governing_cap_basis).to eq("manual_cpa_review")
      expect(result.manual_cpa_review_reasons).to include(Form941x::Calculator::MIXED_RECOVERY_REASON)
    end
  end

  describe "section 6511(c) consent agreements" do
    it "governs the cap inside its active window even while the ordinary window is open" do
      result = evaluate(expected_filing_date: Date.new(2027, 12, 1), **consent)

      expect(result.three_year_expires_on).to eq(Date.new(2030, 4, 15))
      expect(result.consent_active).to be(true)
      expect(result.governing_cap_basis).to eq("active_section_6511c_consent")
      expect(result.recoverable_cap).to eq(BigDecimal("300"))
      expect(result.cap_exceeded).to be(true)
    end

    it "routes an active consent without a verified cap to CPA review" do
      result = evaluate(expected_filing_date: Date.new(2027, 12, 1), **consent(statute_extension_recoverable_cap: nil))

      expect(result.recoverable_cap).to be_nil
      expect(result.manual_cpa_review_reasons.join).to include("no verified recoverable cap")
    end

    it "falls back to the ordinary 2-year lookback once the consent expires" do
      result = evaluate(tax_year: 2022, quarter: 4, original_filed_on: Date.new(2023, 1, 31), overpayment_paid_on: Date.new(2025, 9, 1),
        lookback_eligible_payment_total: BigDecimal("200"), expected_filing_date: Date.new(2027, 6, 1),
        **consent(consent_executed_on: Date.new(2025, 6, 1), consent_assessment_expires_on: Date.new(2026, 10, 15),
          consent_refund_expires_on: Date.new(2027, 4, 15), statute_extension_recoverable_cap: BigDecimal("5000")))

      expect(result.consent_verified).to be(true)
      expect(result.consent_active).to be(false)
      expect(result.two_year_payment_expires_on).to eq(Date.new(2027, 9, 1))
      expect(result.refund_statute_expires_on).to eq(Date.new(2027, 9, 1))
      expect(result.governing_cap_basis).to eq("section_6511b2_two_year_lookback")
      expect(result.recoverable_cap).to eq(BigDecimal("200"))
      expect(result.cap_exceeded).to be(true)
    end

    it "needs the authority, dates, and signed agreement before it counts" do
      result = evaluate(**consent(statute_extension_document_present: false, consent_refund_expires_on: nil))

      expect(result.consent_verified).to be(false)
      expect(result.blocking_reasons.join).to include("the refund claim expiration date", "the signed consent agreement file")
    end

    it "applies section 7503 weekend shifting to consent expiration dates and requires 7502 proof on the shifted day" do
      # Sunday, October 17, 2027 shifts to Monday, October 18, 2027; Saturday, April 17, 2027 shifts to Monday, April 19, 2027.
      shifted_consent = consent(
        consent_executed_on: Date.new(2025, 6, 1),
        consent_assessment_expires_on: Date.new(2027, 4, 17),
        consent_refund_expires_on: Date.new(2027, 10, 17),
        statute_extension_recoverable_cap: BigDecimal("500")
      )
      base_args = {
        tax_year: 2022, quarter: 4, original_filed_on: Date.new(2023, 1, 31),
        overpayment_paid_on: Date.new(2023, 1, 31), expected_filing_date: Date.new(2027, 10, 18),
        **shifted_consent
      }

      with_proof = evaluate(**base_args, postmark_proof: electronic_proof(Date.new(2027, 10, 18)))
      without_proof = evaluate(**base_args)

      expect(with_proof.consent_assessment_expires_on).to eq(Date.new(2027, 4, 19))
      expect(with_proof.consent_refund_expires_on).to eq(Date.new(2027, 10, 18))
      expect(with_proof.assessment_statute_expires_on).to eq(Date.new(2027, 4, 19))
      expect(with_proof.refund_statute_expires_on).to eq(Date.new(2027, 10, 18))
      expect(with_proof.consent_active).to be(true)
      expect(with_proof.refund_statute_expired).to be(false)
      expect(with_proof.section_7502_proof_required).to be(true)
      expect(with_proof.section_7502_proof_valid).to be(true)
      expect(with_proof.blocking_reasons).to be_empty

      expect(without_proof.consent_active).to be(true)
      expect(without_proof.section_7502_proof_required).to be(true)
      expect(without_proof.section_7502_proof_valid).to be(false)
      expect(without_proof.blocking_reasons.join).to include("7503-shifted section 6511(c) consent refund deadline")

      # Underreported return filed on the shifted consent assessment expiration date (Monday, April 19, 2027).
      underreported_without_proof = evaluate(
        tax_year: 2022, quarter: 4, process_type: "underreported", overreporting_recovery_kind: nil,
        total_tax_correction: BigDecimal("124"), original_filed_on: Date.new(2023, 1, 31),
        overpayment_paid_on: nil, expected_filing_date: Date.new(2027, 4, 19),
        discovery_date: Date.new(2027, 3, 10), underpayment_paid_on: Date.new(2027, 4, 19),
        underpayment_payment_reference: "EFTPS-0001", **shifted_consent
      )
      expect(underreported_without_proof.assessment_statute_expires_on).to eq(Date.new(2027, 4, 19))
      expect(underreported_without_proof.section_7502_proof_required).to be(true)
      expect(underreported_without_proof.blocking_reasons.join).to include("7503-shifted section 6511(c) consent assessment deadline")
    end
  end

  describe "section 7502 timely-mailing proof" do
    it "uses the postmark date and accepts complete proof at an ordinary deadline" do
      proof = { "relies_on_section_7502" => true, "proof_type" => "certified_registered_mail", "postmark_date" => "2027-05-28",
                "carrier_or_channel" => "USPS Certified Mail", "tracking_or_receipt_reference" => "TRACK-0001" }
      result = evaluate(lookback_eligible_payment_total: BigDecimal("500"), postmark_proof: proof)

      expect(result.effective_filing_date).to eq(Date.new(2027, 5, 28))
      expect(result.filing_date_basis).to eq("section_7502_postmark")
      expect(result.section_7502_proof_required).to be(true)
      expect(result.section_7502_proof_valid).to be(true)
      expect(result.blocking_reasons).to be_empty
    end

    it "blocks when timeliness relies on mailing without qualifying proof" do
      result = evaluate(postmark_proof: { "relies_on_section_7502" => true, "proof_type" => "usps_postmark" })

      expect(result.section_7502_proof_valid).to be(false)
      expect(result.blocking_reasons.join).to include("timeliness relies on the mailing date")
    end

    it "routes a disputed postmark to CPA review" do
      result = evaluate(postmark_proof: electronic_proof(Date.new(2027, 6, 1)).merge("non_standard_postmark_dispute" => true))

      expect(result.manual_cpa_review_reasons.join).to include("non-standard or disputed")
    end

    it "flags an expected filing date that already passed" do
      result = evaluate(expected_filing_date: Date.new(2027, 5, 1), today: Date.new(2027, 6, 1))

      expect(result.blocking_reasons.join).to include("expected filing date 2027-05-01 has passed")
    end
  end

  describe "interest-free underreporting (26 CFR 31.6205-1)" do
    def underreported(**overrides)
      evaluate(process_type: "underreported", overreporting_recovery_kind: nil, total_tax_correction: BigDecimal("124"),
        overpayment_paid_on: nil, discovery_date: Date.new(2026, 11, 20), today: Date.new(2026, 12, 10),
        expected_filing_date: Date.new(2026, 12, 15), underpayment_paid_on: Date.new(2026, 12, 10),
        underpayment_payment_reference: "EFTPS-0001", **overrides)
    end

    def check(result, key)
      result.interest_free_checks.find { |item| item[:key] == key }
    end

    it "is interest-free when all four requirements pass" do
      result = underreported

      expect(result.discovery_due_date).to eq(Date.new(2027, 2, 1)) # January 31, 2027 is a Sunday
      expect(result.interest_free_checks.pluck(:status)).to all(eq("pass"))
      expect(result.timely_by_discovery_due_date).to be(true)
      expect(result.interest_free_eligible).to be(true)
      expect(result.refund_statute_expires_on).to be_nil
      expect(result.manual_cpa_review_reasons).to be_empty
    end

    it "is not interest-free and needs CPA review once the assessment period expired" do
      result = underreported(tax_year: 2020, quarter: 2, original_filed_on: Date.new(2020, 7, 31))

      expect(check(result, "open_assessment_period")[:status]).to eq("fail")
      expect(result.interest_free_eligible).to be(false)
      expect(result.manual_cpa_review_reasons.join).to include("assessment period expired on 2024-04-15")
    end

    it "is not interest-free when filed after the discovery due date" do
      result = underreported(discovery_date: Date.new(2026, 7, 10))

      expect(result.discovery_due_date).to eq(Date.new(2026, 11, 2)) # October 31, 2026 is a Saturday
      expect(check(result, "timely_by_discovery_due_date")[:status]).to eq("fail")
      expect(result.timely_by_discovery_due_date).to be(false)
      expect(result.interest_free_eligible).to be(false)
    end

    it "keeps filing timeliness separate from unpaid or late-paid tax and notes adjusted-due-date interest" do
      unpaid = underreported(underpayment_paid_on: nil)
      late_paid = underreported(underpayment_paid_on: Date.new(2026, 12, 18))

      [ unpaid, late_paid ].each do |result|
        expect(result.timely_by_discovery_due_date).to be(true)
        expect(check(result, "full_payment_by_filing")[:status]).to eq("fail")
        expect(result.interest_free_eligible).to be(false)
        expect(result.warnings.join).to include("adjusted return due date (2027-02-01)")
        expect(result.warnings.join).not_to include("original due date")
      end
      expect(check(unpaid, "full_payment_by_filing")[:message]).to include("paired Claim does not count")
      expect(check(late_paid, "full_payment_by_filing")[:message]).to include("after the filing date 2026-12-15")
    end

    it "prohibits paired Claim credits from satisfying Adjustment payment and exposes paired_claim_credit_prohibited" do
      unpaid_paired = underreported(underpayment_paid_on: nil, underpayment_payment_reference: nil, paired_with_claim: true)
      expect(unpaid_paired.paired_claim_credit_prohibited).to be(true)
      expect(unpaid_paired.paired_claim_credit_notice).to eq(described_class::PAIRED_CLAIM_CREDIT_PROHIBITED_NOTICE)
      expect(unpaid_paired.interest_free_eligible).to be(false)
      expect(unpaid_paired.payload).to include(
        paired_claim_credit_prohibited: true,
        paired_claim_credit_notice: described_class::PAIRED_CLAIM_CREDIT_PROHIBITED_NOTICE
      )

      claim_credit_ref = underreported(
        underpayment_paid_on: Date.new(2026, 12, 10),
        underpayment_payment_reference: "Paired Claim credit offset",
        paired_with_claim: true
      )
      expect(claim_credit_ref.interest_free_eligible).to be(false)
      expect(check(claim_credit_ref, "full_payment_by_filing")[:status]).to eq("fail")
      expect(check(claim_credit_ref, "full_payment_by_filing")[:message]).to include("cannot cite a paired Claim credit")

      independent_paid = underreported(
        underpayment_paid_on: Date.new(2026, 12, 10),
        underpayment_payment_reference: "EFTPS-941X-001",
        paired_with_claim: true
      )
      expect(independent_paid.paired_claim_credit_prohibited).to be(true)
      expect(independent_paid.interest_free_eligible).to be(true)
    end

    it "fails the timely-filing check when timely mailing lacks proof" do
      result = underreported(postmark_proof: { "relies_on_section_7502" => true })

      expect(check(result, "timely_by_discovery_due_date")[:message]).to include("section 7502 proof is incomplete")
      expect(result.timely_by_discovery_due_date).to be(false)
    end

    it "requires section 7502 proof when filing on a 7503-shifted discovery due date" do
      # Discovery in Q4 2026: January 31, 2027 is a Sunday, shifted to Monday, February 1, 2027.
      without_proof = underreported(today: Date.new(2027, 2, 1), expected_filing_date: Date.new(2027, 2, 1),
        underpayment_paid_on: Date.new(2027, 2, 1))
      with_proof = underreported(today: Date.new(2027, 2, 1), expected_filing_date: Date.new(2027, 2, 1),
        underpayment_paid_on: Date.new(2027, 2, 1), postmark_proof: electronic_proof(Date.new(2027, 2, 1)))

      expect(without_proof.section_7502_proof_required).to be(true)
      expect(without_proof.timely_by_discovery_due_date).to be(false)
      expect(without_proof.interest_free_eligible).to be(false)
      expect(check(without_proof, "timely_by_discovery_due_date")[:message]).to include("7503-shifted discovery due date")
      expect(with_proof.timely_by_discovery_due_date).to be(true)
      expect(with_proof.interest_free_eligible).to be(true)
    end

    it "still fails timely_by_discovery_due_date without 7502 proof when the 3-year and discovery deadlines collide on 2027-02-01" do
      # Original filed late on 2024-01-31 -> 3-year expires 2027-01-31 (Sun) -> shifted 2027-02-01.
      # Q4 2026 discovery -> discovery due date 2027-01-31 (Sun) -> shifted 2027-02-01.
      collision = underreported(
        tax_year: 2022, quarter: 4, original_filed_on: Date.new(2024, 1, 31),
        discovery_date: Date.new(2026, 11, 20), today: Date.new(2027, 2, 1),
        expected_filing_date: Date.new(2027, 2, 1), underpayment_paid_on: Date.new(2027, 2, 1)
      )

      expect(collision.three_year_expires_on).to eq(Date.new(2027, 2, 1))
      expect(collision.discovery_due_date).to eq(Date.new(2027, 2, 1))
      expect(collision.section_7502_proof_required).to be(true)
      expect(collision.timely_by_discovery_due_date).to be(false)
      expect(collision.interest_free_eligible).to be(false)
      expect(check(collision, "timely_by_discovery_due_date")[:message]).to include("7503-shifted discovery due date")
    end

    described_class::INTEREST_FREE_EXCLUSIONS.each do |reason, label|
      it "is not interest-free and needs CPA review for #{reason}" do
        result = underreported(interest_free_exclusion_reason: reason)

        expect(check(result, "no_statutory_exclusion")[:status]).to eq("fail")
        expect(check(result, "no_statutory_exclusion")[:message]).to eq("Excluded: #{label}.")
        expect(result.interest_free_eligible).to be(false)
        expect(result.manual_cpa_review_required).to be(true)
        expect(result.warnings.join).not_to include("original due date")
      end
    end

    it "labels irs_examination accurately per 26 CFR 31.6205-1(a)(6)" do
      expect(described_class::INTEREST_FREE_EXCLUSIONS.fetch("irs_examination"))
        .to eq("Issue raised in an IRS examination of a prior return period")
    end
  end
end
