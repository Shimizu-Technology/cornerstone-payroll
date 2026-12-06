# frozen_string_literal: true

require "rails_helper"

RSpec.describe Form941x::ScheduleBEngine do
  def evaluate(**overrides)
    defaults = {
      tax_year: 2026,
      quarter: 3,
      process_type: "underreported",
      total_tax_correction: BigDecimal("124.00"),
      discovery_date_present: true,
      timely_by_discovery_due_date: true,
      amended_schedule_b: { "depositor_schedule" => "semiweekly" }
    }
    described_class.new(**defaults.merge(overrides)).call
  end

  describe "all five IRS Schedule B modes" do
    it "routes a monthly depositor with no FTD penalty or contest to not_applicable_monthly" do
      result = evaluate(amended_schedule_b: { "depositor_schedule" => "monthly" })

      expect(result.mode).to eq("not_applicable_monthly")
      expect(result.readiness_blockers).to be_empty
      expect(result.manual_cpa_review_required).to be(false)
    end

    it "routes a semiweekly timely underreported increase to omitted_timely_increase" do
      result = evaluate(
        process_type: "underreported",
        timely_by_discovery_due_date: true,
        amended_schedule_b: { "depositor_schedule" => "semiweekly" }
      )

      expect(result.mode).to eq("omitted_timely_increase")
      expect(result.readiness_blockers).to be_empty
      expect(result.manual_cpa_review_required).to be(false)
    end

    it "routes a semiweekly tax decrease with no assessed FTD penalty to omitted_decrease_no_ftd_penalty" do
      %w[overreported_adjustment overreported_claim].each do |process_type|
        result = evaluate(
          process_type: process_type,
          total_tax_correction: BigDecimal("-124.00"),
          discovery_date_present: false,
          timely_by_discovery_due_date: nil,
          amended_schedule_b: { "depositor_schedule" => "semiweekly", "has_assessed_ftd_penalty" => false }
        )

        expect(result.mode).to eq("omitted_decrease_no_ftd_penalty")
        expect(result.readiness_blockers).to be_empty
        expect(result.manual_cpa_review_required).to be(false)
      end
    end

    it "routes a semiweekly late underreported increase to reconciled_amended_schedule_b with strict $0.00 tolerance" do
      base_schedule = {
        "depositor_schedule" => "semiweekly",
        "original_line_12_total_tax" => "10000.00",
        "daily_liabilities" => {
          "month_1" => { "15" => "3374.67" },
          "month_2" => { "15" => "3374.67" },
          "month_3" => { "15" => "3374.66" }
        }
      }

      reconciled = evaluate(
        process_type: "underreported",
        timely_by_discovery_due_date: false,
        amended_schedule_b: base_schedule
      )
      expect(reconciled.mode).to eq("reconciled_amended_schedule_b")
      expect(reconciled.resolved_target_total_liability).to eq(BigDecimal("10124.00"))
      expect(reconciled.quarter_total).to eq(BigDecimal("10124.00"))
      expect(reconciled.reconciliation_difference).to eq(BigDecimal("0.00"))
      expect(reconciled.reconciled).to be(true)
      expect(reconciled.readiness_blockers).to be_empty

      # 1-cent mismatch MUST block readiness
      off_by_one_cent = base_schedule.deep_dup
      off_by_one_cent["daily_liabilities"]["month_3"]["15"] = "3374.65"
      mismatched = evaluate(
        process_type: "underreported",
        timely_by_discovery_due_date: false,
        amended_schedule_b: off_by_one_cent
      )
      expect(mismatched.mode).to eq("reconciled_amended_schedule_b")
      expect(mismatched.reconciled).to be(false)
      expect(mismatched.reconciliation_difference).to eq(BigDecimal("-0.01"))
      expect(mismatched.readiness_blockers.join).to include("penny-for-penny", "-$0.01")
    end

    it "routes a semiweekly tax decrease with an assessed FTD penalty to reconciled_amended_schedule_b with strict $0.00 tolerance" do
      reconciled = evaluate(
        process_type: "overreported_claim",
        total_tax_correction: BigDecimal("-124.00"),
        discovery_date_present: false,
        timely_by_discovery_due_date: nil,
        amended_schedule_b: {
          "depositor_schedule" => "semiweekly",
          "has_assessed_ftd_penalty" => true,
          "original_line_12_total_tax" => "10000.00",
          "daily_liabilities" => {
            "month_1" => { "15" => "3292.00" },
            "month_2" => { "15" => "3292.00" },
            "month_3" => { "15" => "3292.00" }
          }
        }
      )
      expect(reconciled.mode).to eq("reconciled_amended_schedule_b")
      expect(reconciled.resolved_target_total_liability).to eq(BigDecimal("9876.00"))
      expect(reconciled.reconciled).to be(true)
      expect(reconciled.readiness_blockers).to be_empty

      # 1-cent overage refuses reconciliation
      over_by_one_cent = evaluate(
        process_type: "overreported_claim",
        total_tax_correction: BigDecimal("-124.00"),
        discovery_date_present: false,
        timely_by_discovery_due_date: nil,
        amended_schedule_b: {
          "depositor_schedule" => "semiweekly",
          "has_assessed_ftd_penalty" => true,
          "target_total_liability" => "9876.00",
          "daily_liabilities" => {
            "month_1" => { "15" => "3292.00" },
            "month_2" => { "15" => "3292.00" },
            "month_3" => { "15" => "3292.01" }
          }
        }
      )
      expect(over_by_one_cent.reconciled).to be(false)
      expect(over_by_one_cent.reconciliation_difference).to eq(BigDecimal("0.01"))
      expect(over_by_one_cent.readiness_blockers.join).to include("penny-for-penny", "+$0.01")
    end

    it "routes timely increase with Schedule B-caused FTD penalty, prior FTD abatement, or monthly FTD penalty to manual_cpa_schedule_b" do
      schedule_b_caused = evaluate(
        amended_schedule_b: {
          "depositor_schedule" => "semiweekly",
          "has_assessed_ftd_penalty" => true,
          "ftd_penalty_caused_by_schedule_b_error" => true
        }
      )
      expect(schedule_b_caused.mode).to eq("manual_cpa_schedule_b")
      expect(schedule_b_caused.manual_cpa_review_required).to be(true)
      expect(schedule_b_caused.manual_cpa_review_reasons.join).to include("excludes the timely underreported tax increase")

      prior_abatement = evaluate(
        process_type: "overreported_adjustment",
        total_tax_correction: BigDecimal("-50.00"),
        amended_schedule_b: {
          "depositor_schedule" => "semiweekly",
          "prior_ftd_abatement_or_interest_free" => true
        }
      )
      expect(prior_abatement.mode).to eq("manual_cpa_schedule_b")
      expect(prior_abatement.manual_cpa_review_required).to be(true)

      monthly_penalty = evaluate(
        amended_schedule_b: {
          "depositor_schedule" => "monthly",
          "has_assessed_ftd_penalty" => true
        }
      )
      expect(monthly_penalty.mode).to eq("manual_cpa_schedule_b")
      expect(monthly_penalty.manual_cpa_review_required).to be(true)
    end
  end

  describe "FTD penalty distinction regression (decoupled from payment timing)" do
    it "routes ONLY Schedule B-caused FTD penalty to manual_cpa_schedule_b while keeping unrelated FTD penalty omitted_timely_increase" do
      unrelated = evaluate(
        process_type: "underreported",
        timely_by_discovery_due_date: true,
        amended_schedule_b: {
          "depositor_schedule" => "semiweekly",
          "has_assessed_ftd_penalty" => true,
          "ftd_penalty_caused_by_schedule_b_error" => false
        }
      )
      expect(unrelated.mode).to eq("omitted_timely_increase")
      expect(unrelated.manual_cpa_review_required).to be(false)
      expect(unrelated.readiness_blockers).to be_empty

      caused_by_schedule_b = evaluate(
        process_type: "underreported",
        timely_by_discovery_due_date: true,
        amended_schedule_b: {
          "depositor_schedule" => "semiweekly",
          "has_assessed_ftd_penalty" => true,
          "ftd_penalty_caused_by_schedule_b_error" => true
        }
      )
      expect(caused_by_schedule_b.mode).to eq("manual_cpa_schedule_b")
      expect(caused_by_schedule_b.manual_cpa_review_required).to be(true)
    end
  end

  describe "calendar day and money validation" do
    it "validates leap-year February days and rejects invalid calendar days or negative amounts" do
      leap_valid = evaluate(
        tax_year: 2024,
        quarter: 1,
        timely_by_discovery_due_date: false,
        amended_schedule_b: {
          "depositor_schedule" => "semiweekly",
          "target_total_liability" => "500.00",
          "daily_liabilities" => { "month_2" => { "29" => "500.00" } }
        }
      )
      expect(leap_valid.errors).to be_empty
      expect(leap_valid.reconciled).to be(true)

      non_leap_invalid = evaluate(
        tax_year: 2026,
        quarter: 1,
        timely_by_discovery_due_date: false,
        amended_schedule_b: {
          "depositor_schedule" => "semiweekly",
          "target_total_liability" => "500.00",
          "daily_liabilities" => { "month_2" => { "29" => "500.00" } }
        }
      )
      expect(non_leap_invalid.errors.join).to include("February day 29 is not a valid calendar day")

      negative_daily = evaluate(
        timely_by_discovery_due_date: false,
        amended_schedule_b: {
          "depositor_schedule" => "semiweekly",
          "target_total_liability" => "500.00",
          "daily_liabilities" => { "month_1" => { "1" => "-10.00" } }
        }
      )
      expect(negative_daily.errors.join).to include("cannot be negative")
    end

    it "blocks semiweekly underreported review when discovery date is missing" do
      result = evaluate(
        process_type: "underreported",
        discovery_date_present: false,
        timely_by_discovery_due_date: false,
        amended_schedule_b: { "depositor_schedule" => "semiweekly" }
      )
      expect(result.mode).to be_nil
      expect(result.readiness_blockers.join).to include("error discovery date")
    end

    it "emits target-mismatch blocker only in reconciled_amended_schedule_b and rejects Schedule B error flag without assessed FTD penalty" do
      monthly_with_stale_target = evaluate(
        amended_schedule_b: {
          "depositor_schedule" => "monthly",
          "original_line_12_total_tax" => "10000.00",
          "target_total_liability" => "9999.00"
        }
      )
      expect(monthly_with_stale_target.mode).to eq("not_applicable_monthly")
      expect(monthly_with_stale_target.readiness_blockers).to be_empty

      reconciled_mismatch = evaluate(
        timely_by_discovery_due_date: false,
        amended_schedule_b: {
          "depositor_schedule" => "semiweekly",
          "original_line_12_total_tax" => "10000.00",
          "target_total_liability" => "9999.00"
        }
      )
      expect(reconciled_mismatch.mode).to eq("reconciled_amended_schedule_b")
      expect(reconciled_mismatch.readiness_blockers.join).to include("must equal original Form 941 Line 12")

      contradictory_ftd = evaluate(
        amended_schedule_b: {
          "depositor_schedule" => "semiweekly",
          "has_assessed_ftd_penalty" => false,
          "ftd_penalty_caused_by_schedule_b_error" => true
        }
      )
      expect(contradictory_ftd.errors.join).to include("cannot be selected unless an assessed FTD penalty is also selected")
    end
  end
end
