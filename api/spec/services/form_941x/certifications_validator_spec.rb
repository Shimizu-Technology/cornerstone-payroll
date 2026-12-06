# frozen_string_literal: true

require "rails_helper"

RSpec.describe Form941x::CertificationsValidator do
  let(:statute_open) { instance_double(Form941x::StatuteEngine::Result, remaining_refund_days: 180) }
  let(:statute_near_expiry) { instance_double(Form941x::StatuteEngine::Result, remaining_refund_days: 45) }

  def validate(**overrides)
    defaults = {
      tax_year: 2026,
      process_type: "underreported",
      line_values: {
        "line_8_ss_wages" => { "difference" => "1000.00", "tax_correction" => "124.00", "share_split" => "both_shares" }
      },
      claim_bar_errors: [],
      statute: statute_open,
      part2_certifications: {},
      cawr_w2_certification: {
        "line_3_certified" => true,
        "w2_status" => "w2_not_yet_filed",
        "w2c_required" => false,
        "explanation" => "Current-year 2026 Forms W-2 have not yet been filed."
      }
    }
    described_class.new(**defaults.merge(overrides)).call
  end

  describe "Part 2 process-specific certifications" do
    it "rejects overreporting Line 4 or Line 5 certifications on underreported corrections" do
      result = validate(part2_certifications: { "line_4a_repaid_or_reimbursed" => true })
      expect(result.errors.join).to include("Lines 4–5 overreporting certifications do not apply")
    end

    it "enforces Line 4a/4b for employee-share Adjustment and accepts Line 4c for employer-only Adjustment" do
      both_shares_lines = {
        "line_8_ss_wages" => { "difference" => "-1000.00", "tax_correction" => "-124.00", "share_split" => "both_shares" }
      }
      missing = validate(process_type: "overreported_adjustment", line_values: both_shares_lines)
      expect(missing.readiness_blockers.join).to include("Part 2 Line 4 certification")

      employer_only_cert_on_both_shares = validate(
        process_type: "overreported_adjustment",
        line_values: both_shares_lines,
        part2_certifications: { "line_4c_employer_only_or_not_withheld" => true }
      )
      expect(employer_only_cert_on_both_shares.readiness_blockers.join).to include("includes the employee tax share")

      repaid = validate(
        process_type: "overreported_adjustment",
        line_values: both_shares_lines,
        part2_certifications: { "line_4a_repaid_or_reimbursed" => true }
      )
      expect(repaid.readiness_blockers).to be_empty

      employer_only_lines = {
        "line_8_ss_wages" => { "difference" => "-1000.00", "tax_correction" => "-62.00", "share_split" => "employer_only" }
      }
      employer_only_ok = validate(
        process_type: "overreported_adjustment",
        line_values: employer_only_lines,
        part2_certifications: { "line_4c_employer_only_or_not_withheld" => true }
      )
      expect(employer_only_ok.readiness_blockers).to be_empty
    end

    it "enforces Line 5c protective Claim window, Line 43 explanation, and Part 1 Line 2 Claim eligibility" do
      both_shares_lines = {
        "line_8_ss_wages" => { "difference" => "-1000.00", "tax_correction" => "-124.00", "share_split" => "both_shares" }
      }

      barred_claim = validate(
        process_type: "overreported_claim",
        line_values: both_shares_lines,
        claim_bar_errors: [ "Line 7 barred" ],
        statute: statute_near_expiry,
        part2_certifications: {
          "line_5c_protective_claim_pending_consent" => true,
          "line_43_protective_claim_explanation" => "Waiting on employee consents."
        }
      )
      expect(barred_claim.errors.join).to include("barred from the Claim process")

      outside_window = validate(
        process_type: "overreported_claim",
        line_values: both_shares_lines,
        statute: statute_open,
        part2_certifications: {
          "line_5c_protective_claim_pending_consent" => true,
          "line_43_protective_claim_explanation" => "Waiting on employee consents."
        }
      )
      expect(outside_window.readiness_blockers.join).to include("within 90 days")

      missing_line_43 = validate(
        process_type: "overreported_claim",
        line_values: both_shares_lines,
        statute: statute_near_expiry,
        part2_certifications: { "line_5c_protective_claim_pending_consent" => true }
      )
      expect(missing_line_43.readiness_blockers.join).to include("Line 43 explanation")

      valid_protective = validate(
        process_type: "overreported_claim",
        line_values: both_shares_lines,
        statute: statute_near_expiry,
        part2_certifications: {
          "line_5c_protective_claim_pending_consent" => true,
          "line_43_protective_claim_explanation" => "Refund statute expires in 45 days; employee written consents solicited."
        }
      )
      expect(valid_protective.errors).to be_empty
      expect(valid_protective.readiness_blockers).to be_empty
    end
  end

  describe "Part 2 Line 3 CAWR certification" do
    it "applies to all Form 941-X filings and blocks when uncertified or missing explanation" do
      uncertified = validate(cawr_w2_certification: {})
      expect(uncertified.readiness_blockers.join).to include("Part 2 Line 3", "W-2c", "explanation")

      already_filed = validate(w2_already_filed_in_app: true)
      expect(already_filed.readiness_blockers.join).to include("Forms W-2 for 2026 were already filed in this app")
    end

    it "compares linked W-2c batch FICA changes against Form 941-X and requires explanation on discrepancies" do
      company = create(:company)
      employee = create(:employee, company: company)
      batch = W2cCorrectionBatch.create!(
        company: company,
        tax_year: 2026,
        sequence_number: 1,
        target_agencies: %w[ssa drt],
        reason_summary: "Q3 social security wage correction"
      )
      W2cCorrectionItem.create!(
        company: company,
        w2c_correction_batch: batch,
        employee: employee,
        before_ssn: "123456789",
        before_values: W2c::Fields.empty_values.merge("first_name" => "Ana", "last_name" => "Reyes", "social_security_wages" => "10000.00", "social_security_tax_withheld" => "620.00"),
        after_values: W2c::Fields.empty_values.merge("first_name" => "Ana", "last_name" => "Reyes", "social_security_wages" => "11000.00", "social_security_tax_withheld" => "682.00")
      )

      aligned = validate(
        linked_w2c_batch_id: batch.id,
        linked_w2c_batch: batch.reload,
        cawr_w2_certification: { "line_3_certified" => true }
      )
      expect(aligned.readiness_blockers).to be_empty
      expect(aligned.cawr_comparison[:aligned]).to be(true)

      unaligned = validate(
        line_values: {
          "line_8_ss_wages" => { "difference" => "2000.00", "tax_correction" => "248.00", "share_split" => "both_shares" }
        },
        linked_w2c_batch_id: batch.id,
        linked_w2c_batch: batch,
        cawr_w2_certification: { "line_3_certified" => true }
      )
      expect(unaligned.cawr_comparison[:aligned]).to be(false)
      expect(unaligned.readiness_blockers.join).to include("discrepancy explanation")

      explained = validate(
        line_values: {
          "line_8_ss_wages" => { "difference" => "2000.00", "tax_correction" => "248.00", "share_split" => "both_shares" }
        },
        linked_w2c_batch_id: batch.id,
        linked_w2c_batch: batch,
        cawr_w2_certification: {
          "line_3_certified" => true,
          "discrepancy_explanation" => "W-2c batch covers Q3 payroll run 1; remaining $1,000 was already reflected on original W-2."
        }
      )
      expect(explained.readiness_blockers).to be_empty
    end
  end
end
