# frozen_string_literal: true

require "rails_helper"

RSpec.describe Form941x::CertificationsValidator do
  let(:statute_open) do
    instance_double(Form941x::StatuteEngine::Result, remaining_refund_days: 180, refund_statute_expired: false)
  end
  let(:statute_near_expiry) do
    instance_double(Form941x::StatuteEngine::Result, remaining_refund_days: 45, refund_statute_expired: false)
  end
  let(:statute_expired) do
    instance_double(Form941x::StatuteEngine::Result, remaining_refund_days: -5, refund_statute_expired: true)
  end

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
      },
      today: Date.new(2026, 12, 10)
    }
    described_class.new(**defaults.merge(overrides)).call
  end

  describe "Part 2 process-specific certifications (IRS Form 941-X 04/2026)" do
    it "rejects overreporting Line 4 or Line 5 certifications on underreported corrections" do
      result = validate(part2_certifications: { "line_4a_repaid_or_reimbursed" => true })
      expect(result.errors.join).to include("Lines 4–5 overreporting certifications do not apply")
    end

    it "enforces IRS Line 4a/4b/4c rules on overreported Adjustments and rejects employee consent or invalid booleans" do
      both_shares_lines = {
        "line_8_ss_wages" => { "difference" => "-1000.00", "tax_correction" => "-124.00", "share_split" => "both_shares" }
      }
      missing = validate(process_type: "overreported_adjustment", line_values: both_shares_lines)
      expect(missing.readiness_blockers.join).to include("Part 2 Line 4 certification")

      # Employee consent does NOT exist on Line 4 (only on Claim Line 5b)
      legacy_consent = validate(
        process_type: "overreported_adjustment",
        line_values: both_shares_lines,
        part2_certifications: { "line_4b_employee_consent_obtained" => true }
      )
      expect(legacy_consent.errors.join).to include("unsupported fields: line_4b_employee_consent_obtained")

      # Line 4b (employer share only) MUST block whenever employee share is included (even alongside 4a)
      employer_only_cert_on_both_shares = validate(
        process_type: "overreported_adjustment",
        line_values: both_shares_lines,
        part2_certifications: { "line_4b_employer_share_only" => true }
      )
      expect(employer_only_cert_on_both_shares.readiness_blockers.join).to include("Line 4b (employer share only) cannot be selected")

      mixed_4a_4b = validate(
        process_type: "overreported_adjustment",
        line_values: both_shares_lines,
        part2_certifications: { "line_4a_repaid_or_reimbursed" => true, "line_4b_employer_share_only" => true }
      )
      expect(mixed_4a_4b.readiness_blockers.join).to include("Line 4b (employer share only) cannot be selected")

      # Line 4a passes for employee-share Adjustment
      repaid = validate(
        process_type: "overreported_adjustment",
        line_values: both_shares_lines,
        part2_certifications: { "line_4a_repaid_or_reimbursed" => true }
      )
      expect(repaid.errors).to be_empty
      expect(repaid.readiness_blockers).to be_empty

      # Line 4b passes when lines are strictly employer_only
      employer_only_lines = {
        "line_8_ss_wages" => { "difference" => "-1000.00", "tax_correction" => "-62.00", "share_split" => "employer_only" }
      }
      employer_only_ok = validate(
        process_type: "overreported_adjustment",
        line_values: employer_only_lines,
        part2_certifications: { "line_4b_employer_share_only" => true }
      )
      expect(employer_only_ok.readiness_blockers).to be_empty

      # Line 4c (tax not withheld) MUST block if any overreported line was marked actually withheld
      fit_actually_withheld = {
        "line_7_fit_withheld" => {
          "difference" => "-250.00",
          "tax_correction" => "-250.00",
          "withholding_error_kind" => "actually_withheld"
        }
      }
      blocked_4c = validate(
        process_type: "overreported_adjustment",
        line_values: fit_actually_withheld,
        part2_certifications: { "line_4c_not_withheld" => true }
      )
      expect(blocked_4c.readiness_blockers.join).to include("Line 4c (overreported tax not withheld from employees) cannot be selected")

      # Line 4c passes for administrative reporting error (not withheld)
      fit_admin_error = {
        "line_7_fit_withheld" => {
          "difference" => "-250.00",
          "tax_correction" => "-250.00",
          "withholding_error_kind" => "administrative_error"
        }
      }
      admin_4c_ok = validate(
        process_type: "overreported_adjustment",
        line_values: fit_admin_error,
        part2_certifications: { "line_4c_not_withheld" => true }
      )
      expect(admin_4c_ok.readiness_blockers).to be_empty

      # Strict boolean parsing rejects arbitrary strings like "abc" instead of coercing to true
      bad_bool = validate(
        process_type: "overreported_adjustment",
        line_values: both_shares_lines,
        part2_certifications: { "line_4a_repaid_or_reimbursed" => "abc" }
      )
      expect(bad_bool.errors.join).to include("must be true or false")
    end

    it "enforces IRS Line 5a/5b/5c/5d and strict near-expiration protective Claim rules without bypass" do
      both_shares_lines = {
        "line_8_ss_wages" => { "difference" => "-1000.00", "tax_correction" => "-124.00", "share_split" => "both_shares" }
      }
      employer_only_lines = {
        "line_8_ss_wages" => { "difference" => "-1000.00", "tax_correction" => "-62.00", "share_split" => "employer_only" }
      }

      # Line 5b written employee consent is valid on a Claim
      consent_claim = validate(
        process_type: "overreported_claim",
        line_values: both_shares_lines,
        part2_certifications: { "line_5b_employee_consent_obtained" => true }
      )
      expect(consent_claim.errors).to be_empty
      expect(consent_claim.readiness_blockers).to be_empty

      # Line 5c (employer share only) blocks when employee share is included, passes on employer_only
      blocked_5c = validate(
        process_type: "overreported_claim",
        line_values: both_shares_lines,
        part2_certifications: { "line_5c_employer_share_only" => true }
      )
      expect(blocked_5c.readiness_blockers.join).to include("Line 5c (employer share only) cannot be selected")

      ok_5c = validate(
        process_type: "overreported_claim",
        line_values: employer_only_lines,
        part2_certifications: { "line_5c_employer_share_only" => true }
      )
      expect(ok_5c.readiness_blockers).to be_empty

      # Line 5d (not withheld) blocks when any overreported line was actually withheld
      add_med_withheld = {
        "line_13_additional_medicare_wages" => {
          "difference" => "-1000.00",
          "tax_correction" => "-9.00",
          "withholding_error_kind" => "actually_withheld"
        }
      }
      blocked_5d = validate(
        process_type: "overreported_claim",
        line_values: add_med_withheld,
        part2_certifications: { "line_5d_not_withheld" => true }
      )
      expect(blocked_5d.readiness_blockers.join).to include("Line 5d (overreported tax not withheld from employees) cannot be selected")

      # protective_claim_attested bypass is completely removed
      bypass_attempt = validate(
        process_type: "overreported_claim",
        line_values: both_shares_lines,
        statute: statute_open,
        part2_certifications: {
          "near_expiration_protective_claim" => true,
          "protective_claim_attested" => true,
          "line_43_protective_claim_explanation" => "Trying to bypass 90-day window."
        }
      )
      expect(bypass_attempt.errors.join).to include("unsupported fields: protective_claim_attested")

      # Barred Claim (Part 1 Line 2) cannot use protective Claim
      barred_claim = validate(
        process_type: "overreported_claim",
        line_values: both_shares_lines,
        claim_bar_errors: [ "Line 7 barred" ],
        statute: statute_near_expiry,
        part2_certifications: {
          "near_expiration_protective_claim" => true,
          "line_43_protective_claim_explanation" => "Waiting on employee consents."
        }
      )
      expect(barred_claim.errors.join).to include("barred from the Claim process")

      # Outside 90-day window MUST block
      outside_window = validate(
        process_type: "overreported_claim",
        line_values: both_shares_lines,
        statute: statute_open,
        part2_certifications: {
          "near_expiration_protective_claim" => true,
          "line_43_protective_claim_explanation" => "Waiting on employee consents."
        }
      )
      expect(outside_window.readiness_blockers.join).to include("within 90 days")

      # Expired refund statute MUST block
      expired_window = validate(
        process_type: "overreported_claim",
        line_values: both_shares_lines,
        statute: statute_expired,
        part2_certifications: {
          "near_expiration_protective_claim" => true,
          "line_43_protective_claim_explanation" => "Waiting on employee consents."
        }
      )
      expect(expired_window.readiness_blockers.join).to include("within 90 days")

      # Missing Line 43 explanation MUST block
      missing_line_43 = validate(
        process_type: "overreported_claim",
        line_values: both_shares_lines,
        statute: statute_near_expiry,
        part2_certifications: { "near_expiration_protective_claim" => true }
      )
      expect(missing_line_43.readiness_blockers.join).to include("Line 43 explanation")

      # Valid inside 0..90 days with Line 43 explanation passes
      valid_protective = validate(
        process_type: "overreported_claim",
        line_values: both_shares_lines,
        statute: statute_near_expiry,
        part2_certifications: {
          "near_expiration_protective_claim" => true,
          "line_43_protective_claim_explanation" => "Refund statute expires in 45 days; employee written consents solicited."
        }
      )
      expect(valid_protective.errors).to be_empty
      expect(valid_protective.readiness_blockers).to be_empty

      # Clearing near_expiration_protective_claim strips stale Line 43 text
      cleared = validate(
        process_type: "overreported_claim",
        line_values: both_shares_lines,
        statute: statute_near_expiry,
        part2_certifications: {
          "line_5b_employee_consent_obtained" => true,
          "near_expiration_protective_claim" => false,
          "line_43_protective_claim_explanation" => "Stale protective text"
        }
      )
      expect(cleared.part2_certifications).not_to have_key("line_43_protective_claim_explanation")
    end
  end

  describe "Part 2 Line 3 CAWR certification" do
    it "enforces strict CAWR status, w2c_required, batch-link consistency, and prior-year rules" do
      uncertified = validate(cawr_w2_certification: {})
      expect(uncertified.readiness_blockers.join).to include("Part 2 Line 3", "W-2 / W-2c status", "W-2c", "explanation")

      already_filed = validate(w2_already_filed_in_app: true)
      expect(already_filed.readiness_blockers.join).to include("Forms W-2 for 2026 were already filed in this app")

      # Prior-year w2_not_yet_filed MUST block
      prior_year_not_filed = validate(
        tax_year: 2025,
        today: Date.new(2026, 12, 10),
        cawr_w2_certification: {
          "line_3_certified" => true,
          "w2_status" => "w2_not_yet_filed",
          "w2c_required" => false,
          "explanation" => "Should not allow not-yet-filed for 2025 in 2026."
        }
      )
      expect(prior_year_not_filed.readiness_blockers.join).to include("prior tax year 2025")

      # Contradictory unlinked combinations MUST be rejected
      pending_with_false = validate(
        cawr_w2_certification: {
          "line_3_certified" => true,
          "w2_status" => "w2c_pending_preparation",
          "w2c_required" => false,
          "explanation" => "Contradictory."
        }
      )
      expect(pending_with_false.errors.join).to include("w2c_pending_preparation requires w2c_required to be true")

      outside_with_false = validate(
        cawr_w2_certification: {
          "line_3_certified" => true,
          "w2_status" => "w2c_filed_outside_app",
          "w2c_required" => false,
          "explanation" => "Contradictory."
        }
      )
      expect(outside_with_false.errors.join).to include("w2c_filed_outside_app requires w2c_required to be true")

      accurate_with_true = validate(
        cawr_w2_certification: {
          "line_3_certified" => true,
          "w2_status" => "w2_already_accurate",
          "w2c_required" => true,
          "explanation" => "Contradictory."
        }
      )
      expect(accurate_with_true.errors.join).to include("w2_already_accurate cannot be combined with w2c_required set to true")

      not_filed_with_true = validate(
        cawr_w2_certification: {
          "line_3_certified" => true,
          "w2_status" => "w2_not_yet_filed",
          "w2c_required" => true,
          "explanation" => "Contradictory."
        }
      )
      expect(not_filed_with_true.errors.join).to include("w2_not_yet_filed cannot be combined with w2c_required set to true")

      linked_status_without_batch = validate(
        cawr_w2_certification: {
          "line_3_certified" => true,
          "w2_status" => "w2c_linked",
          "w2c_required" => true,
          "explanation" => "No batch attached."
        }
      )
      expect(linked_status_without_batch.errors.join).to include("w2c_linked requires a linked W-2c correction batch")

      # Valid unlinked paths pass
      valid_outside = validate(
        tax_year: 2025,
        cawr_w2_certification: {
          "line_3_certified" => true,
          "w2_status" => "w2c_filed_outside_app",
          "w2c_required" => true,
          "explanation" => "Forms W-2c filed directly through SSA BSO."
        }
      )
      expect(valid_outside.errors).to be_empty
      expect(valid_outside.readiness_blockers).to be_empty

      valid_pending = validate(
        tax_year: 2025,
        cawr_w2_certification: {
          "line_3_certified" => true,
          "w2_status" => "w2c_pending_preparation",
          "w2c_required" => true,
          "explanation" => "W-2c batch will be prepared once final payroll reconciliation closes."
        }
      )
      expect(valid_pending.errors).to be_empty
      expect(valid_pending.readiness_blockers).to be_empty

      # Invalid boolean string in CAWR rejected
      bad_cawr_bool = validate(
        cawr_w2_certification: {
          "line_3_certified" => "abc",
          "w2_status" => "w2_not_yet_filed",
          "w2c_required" => false,
          "explanation" => "Bad bool."
        }
      )
      expect(bad_cawr_bool.errors.join).to include("must be true or false")
    end

    it "compares linked W-2c batch FICA changes using tax-year config, rejects conflicting status, and binds discrepancy explanations to reviewed snapshots" do
      company = create(:company)
      employee = create(:employee, company: company)
      batch = W2cCorrectionBatch.create!(
        company: company,
        tax_year: 2026,
        sequence_number: 1,
        target_agencies: %w[ssa drt],
        reason_summary: "Q3 social security wage correction"
      )
      item = W2cCorrectionItem.create!(
        company: company,
        w2c_correction_batch: batch,
        employee: employee,
        before_ssn: "123456789",
        before_values: W2c::Fields.empty_values.merge("first_name" => "Ana", "last_name" => "Reyes", "social_security_wages" => "10000.00", "social_security_tax_withheld" => "620.00"),
        after_values: W2c::Fields.empty_values.merge("first_name" => "Ana", "last_name" => "Reyes", "social_security_wages" => "11000.00", "social_security_tax_withheld" => "682.00")
      )

      # Conflicting unlinked status with linked batch MUST be rejected
      conflicting_status = validate(
        linked_w2c_batch_id: batch.id,
        linked_w2c_batch: batch.reload,
        cawr_w2_certification: { "line_3_certified" => true, "w2_status" => "w2_already_accurate" }
      )
      expect(conflicting_status.errors.join).to include("requires Part 2 Line 3 W-2 status to be w2c_linked")

      aligned = validate(
        linked_w2c_batch_id: batch.id,
        linked_w2c_batch: batch.reload,
        cawr_w2_certification: { "line_3_certified" => true }
      )
      expect(aligned.errors).to be_empty
      expect(aligned.readiness_blockers).to be_empty
      expect(aligned.cawr_comparison[:aligned]).to be(true)

      # Discrepancy without explanation blocks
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

      # Discrepancy explanation WITHOUT reviewed_discrepancy_snapshot blocks
      unconfirmed = validate(
        line_values: {
          "line_8_ss_wages" => { "difference" => "2000.00", "tax_correction" => "248.00", "share_split" => "both_shares" }
        },
        linked_w2c_batch_id: batch.id,
        linked_w2c_batch: batch,
        cawr_w2_certification: {
          "line_3_certified" => true,
          "discrepancy_explanation" => "W-2c batch covers Q3 payroll run 1."
        }
      )
      expect(unconfirmed.readiness_blockers.join).to include("changed after the discrepancy explanation was recorded")

      # Discrepancy explanation WITH matching reviewed_discrepancy_snapshot passes
      reviewed_snapshot = unaligned.cawr_comparison[:discrepancy_snapshot]
      explained = validate(
        line_values: {
          "line_8_ss_wages" => { "difference" => "2000.00", "tax_correction" => "248.00", "share_split" => "both_shares" }
        },
        linked_w2c_batch_id: batch.id,
        linked_w2c_batch: batch,
        cawr_w2_certification: {
          "line_3_certified" => true,
          "discrepancy_explanation" => "W-2c batch covers Q3 payroll run 1; remaining $1,000 was already reflected on original W-2.",
          "reviewed_discrepancy_snapshot" => reviewed_snapshot
        }
      )
      expect(explained.readiness_blockers).to be_empty

      # Editing the linked W-2c batch so the gap changes invalidates the reviewed snapshot
      item.update!(
        after_values: item.after_values.merge("social_security_wages" => "10500.00", "social_security_tax_withheld" => "651.00")
      )
      drifted = validate(
        line_values: {
          "line_8_ss_wages" => { "difference" => "2000.00", "tax_correction" => "248.00", "share_split" => "both_shares" }
        },
        linked_w2c_batch_id: batch.id,
        linked_w2c_batch: batch.reload,
        cawr_w2_certification: {
          "line_3_certified" => true,
          "discrepancy_explanation" => "W-2c batch covers Q3 payroll run 1; remaining $1,000 was already reflected on original W-2.",
          "reviewed_discrepancy_snapshot" => reviewed_snapshot
        }
      )
      expect(drifted.readiness_blockers.join).to include("changed after the discrepancy explanation was recorded")

      # Pulls employee SS rate from AnnualTaxConfig for the tax year when configured
      AnnualTaxConfig.where(tax_year: 2026).delete_all
      AnnualTaxConfig.create!(
        tax_year: 2026,
        ss_wage_base: 184_500,
        ss_rate: 0.05,
        medicare_rate: 0.0145,
        additional_medicare_rate: 0.009,
        additional_medicare_threshold: 200_000,
        verification_status: "draft"
      )
      custom_rate = validate(
        linked_w2c_batch_id: batch.id,
        linked_w2c_batch: batch.reload,
        cawr_w2_certification: { "line_3_certified" => true }
      )
      expect(custom_rate.cawr_comparison.dig(:form_941x_fica_deltas, "social_security_tax_withheld")).to eq("50.00")
    end
  end
end
