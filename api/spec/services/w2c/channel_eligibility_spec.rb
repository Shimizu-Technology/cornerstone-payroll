# frozen_string_literal: true

require "rails_helper"

RSpec.describe W2c::ChannelEligibility do
  include ActiveSupport::Testing::TimeHelpers

  let(:company) { create(:company) }
  let(:employee) { create(:employee, company: company, first_name: "Ana", last_name: "Reyes") }

  def build_batch(tax_year: 2025, target_agencies: %w[ssa drt], channel: nil, external_ref: nil, metadata: {}, items_spec: nil)
    batch = W2cCorrectionBatch.create!(
      company: company,
      tax_year: tax_year,
      sequence_number: W2cCorrectionBatch.next_sequence_number(company_id: company.id, tax_year: tax_year),
      target_agencies: target_agencies,
      status: "draft",
      reason_summary: "Correction",
      ssa_submission_channel: channel,
      ssa_external_original_reference: external_ref,
      ssa_original_complete_metadata: metadata
    )

    Array(items_spec || [ { employee: employee, before: w2c_values, after: w2c_values(social_security_wages: "51000.00") } ]).each do |spec|
      W2cCorrectionItem.create!(
        company: company,
        w2c_correction_batch: batch,
        employee: spec[:employee],
        before_ssn: spec[:before_ssn] || "123456789",
        after_ssn: spec[:after_ssn],
        before_values: spec[:before],
        after_values: spec[:after]
      )
    end
    batch.reload
  end

  describe "IRS T.D. 9972 threshold keyed strictly to required filing year" do
    it "applies the pre-2024 250-return threshold to tax year 2022 even if filed late in 2024" do
      batch = build_batch(
        tax_year: 2022,
        external_ref: {
          "provider_label" => "Prior Provider",
          "confirmation_number" => "PAPER-2022",
          "original_filed_on" => "2024-03-15", # Late actual filing date in 2024!
          "original_medium" => "paper"
        },
        metadata: { "original_return_count" => 15 }
      )

      result = described_class.evaluate(batch)
      expect(result.required_filing_year).to eq(2023)
      expect(result.threshold_applied).to eq(250)
      expect(result.threshold_rule).to eq("pre_2024_250_per_return_type")
      expect(result.efile_required_for_original).to be(false)
      expect(result.recommended_channel).to eq("paper_ssa")
      expect(result.allowed_channels).to eq(%w[paper_ssa])
      expect(result.blocked_channels.keys).to contain_exactly("efw2c_upload", "bso_direct_entry")
    end

    it "applies the 2024+ 10-return aggregate threshold to tax year 2023" do
      batch = build_batch(
        tax_year: 2023,
        external_ref: {
          "provider_label" => "Prior Provider",
          "confirmation_number" => "PAPER-2023",
          "original_filed_on" => "2024-01-31",
          "original_medium" => "paper"
        },
        metadata: { "original_return_count" => 15 }
      )

      result = described_class.evaluate(batch)
      expect(result.required_filing_year).to eq(2024)
      expect(result.threshold_applied).to eq(10)
      expect(result.threshold_rule).to eq("2024_plus_10_aggregate")
      expect(result.efile_required_for_original).to be(true)
      expect(result.recommended_channel).to eq("efw2c_upload")
      expect(result.allowed_channels).to contain_exactly("efw2c_upload", "bso_direct_entry")
      expect(result.blocked_channels).to have_key("paper_ssa")
    end
  end

  describe "3-way IRS channel eligibility matrix & BSO 25-form cap" do
    it "mandatory e-file blocks paper_ssa without Form 8508 waiver, and routes to manual review with Form 8508 waiver" do
      batch = build_batch(
        channel: "paper_ssa",
        external_ref: w2c_external_reference(original_medium: "electronic", efile_required_for_original: true)
      )

      blocked = described_class.evaluate(batch)
      expect(blocked.allowed_channels).to contain_exactly("efw2c_upload", "bso_direct_entry")
      expect(blocked.blocked_channels).to have_key("paper_ssa")
      expect(blocked.eligible?).to be(false)

      batch.update!(ssa_original_complete_metadata: {
        "form_8508_waiver" => { "reference" => "IRS-8508-2026-01", "approved_on" => "2026-02-10" }
      })
      waived = described_class.evaluate(batch.reload)
      expect(waived.allowed_channels).to include("paper_ssa")
      expect(waived.form_8508_waiver_documented).to be(true)
      expect(waived.manual_ssa_review_required).to be(true)
      expect(waived.manual_ssa_review_reasons.join).to include("Form 8508")
      expect(waived.eligible?).to be(false) # requires manual SSA review sign-off before ready_to_file
    end

    it "voluntary electronic original blocks paper_ssa (subject to Form 8508 waiver review path)" do
      batch = build_batch(
        channel: "paper_ssa",
        external_ref: w2c_external_reference(original_medium: "electronic", efile_required_for_original: false)
      )

      result = described_class.evaluate(batch)
      expect(result.allowed_channels).to contain_exactly("efw2c_upload", "bso_direct_entry")
      expect(result.blocked_channels["paper_ssa"]).to match(/voluntary e-file/i)
      expect(result.eligible?).to be(false)
    end

    it "permitted paper original requires paper_ssa and blocks BOTH electronic routes" do
      batch = build_batch(
        channel: "efw2c_upload",
        external_ref: w2c_external_reference(original_medium: "paper", efile_required_for_original: false)
      )

      result = described_class.evaluate(batch)
      expect(result.recommended_channel).to eq("paper_ssa")
      expect(result.allowed_channels).to eq(%w[paper_ssa])
      expect(result.blocked_channels.keys).to contain_exactly("efw2c_upload", "bso_direct_entry")
      expect(result.eligible?).to be(false)
    end

    it "allows bso_direct_entry at 25 SSA-reportable items and blocks it at 26" do
      items_25 = (1..25).map do |idx|
        emp = create(:employee, company: company, first_name: "Emp#{idx}", last_name: "Test")
        { employee: emp, before: w2c_values(first_name: "Emp#{idx}", last_name: "Test"), after: w2c_values(first_name: "Emp#{idx}", last_name: "Test", social_security_wages: "51000.00") }
      end
      batch = build_batch(
        channel: "bso_direct_entry",
        external_ref: w2c_external_reference(original_medium: "electronic", efile_required_for_original: true),
        items_spec: items_25
      )
      expect(described_class.evaluate(batch).channel_allowed?("bso_direct_entry")).to be(true)

      emp26 = create(:employee, company: company, first_name: "Emp26", last_name: "Test")
      W2cCorrectionItem.create!(
        company: company,
        w2c_correction_batch: batch,
        employee: emp26,
        before_ssn: "123456789",
        before_values: w2c_values(first_name: "Emp26", last_name: "Test"),
        after_values: w2c_values(first_name: "Emp26", last_name: "Test", social_security_wages: "51000.00")
      )
      over = described_class.evaluate(batch.reload)
      expect(over.channel_allowed?("bso_direct_entry")).to be(false)
      expect(over.blocked_channels["bso_direct_entry"]).to include("25")
      expect(over.eligible?).to be(false)
    end
  end

  describe "territorial Guam exclusion across all three SSA channels" do
    it "omits Guam-only Box 1/2 employees from SSA payload and strips Boxes 1-2 from mixed employees" do
      guam_only_emp = create(:employee, company: company, first_name: "Elena", last_name: "Santos")
      batch = build_batch(
        external_ref: w2c_external_reference,
        items_spec: [
          {
            employee: employee,
            before: w2c_values(wages_tips_other_comp: "50000.00", guam_income_tax_withheld: "4000.00", social_security_wages: "50000.00"),
            after: w2c_values(wages_tips_other_comp: "52000.00", guam_income_tax_withheld: "4200.00", social_security_wages: "51000.00")
          },
          {
            employee: guam_only_emp,
            before: w2c_values(first_name: "Elena", last_name: "Santos", wages_tips_other_comp: "40000.00", guam_income_tax_withheld: "3000.00"),
            after: w2c_values(first_name: "Elena", last_name: "Santos", wages_tips_other_comp: "41000.00", guam_income_tax_withheld: "3100.00")
          }
        ]
      )

      result = described_class.evaluate(batch)
      expect(result.ssa_reportable_count).to eq(1)
      expect(result.guam_only_excluded_count).to eq(1)

      payload = described_class.ssa_channel_payload(batch)
      expect(payload.size).to eq(1)
      expect(payload.first[:employee_id]).to eq(employee.id)
      expect(payload.first[:before_values]).not_to have_key("wages_tips_other_comp")
      expect(payload.first[:before_values]).not_to have_key("guam_income_tax_withheld")
      expect(payload.first[:after_values]).not_to have_key("wages_tips_other_comp")
      expect(payload.first[:after_values]).not_to have_key("guam_income_tax_withheld")
      expect(payload.first[:changed_fields]).to eq(%w[social_security_wages])
    end

    it "blocks SSA submission when every employee only changes Guam Boxes 1-2" do
      batch = build_batch(
        external_ref: w2c_external_reference,
        items_spec: [
          {
            employee: employee,
            before: w2c_values(wages_tips_other_comp: "50000.00", guam_income_tax_withheld: "4000.00"),
            after: w2c_values(wages_tips_other_comp: "52000.00", guam_income_tax_withheld: "4200.00")
          }
        ]
      )

      result = described_class.evaluate(batch)
      expect(result.ssa_reportable_count).to eq(0)
      expect(result.recommended_channel).to eq("not_applicable_guam_only")
      expect(result.allowed_channels).to be_empty
      expect(result.eligible?).to be(false)
    end
  end

  describe "SSA 3-year, 3-month, 15-day wage-reduction window (Pub. 42-014 §3.1)" do
    it "allows wage reductions on April 15 of tax_year + 4 and routes April 16 to manual SSA review" do
      batch = build_batch(
        tax_year: 2022,
        channel: "efw2c_upload",
        external_ref: w2c_external_reference(original_filed_on: "2023-01-25"),
        items_spec: [
          {
            employee: employee,
            before: w2c_values(social_security_wages: "50000.00"),
            after: w2c_values(social_security_wages: "48000.00") # reduction!
          }
        ]
      )

      on_time = described_class.evaluate(batch, as_of: Date.new(2026, 4, 15))
      expect(on_time.wage_reduction_cutoff_date).to eq(Date.new(2026, 4, 15))
      expect(on_time.wage_reduction_outside_window).to be(false)
      expect(on_time.manual_ssa_review_required).to be(false)
      expect(on_time.eligible?).to be(true)

      outside = described_class.evaluate(batch, as_of: Date.new(2026, 4, 16))
      expect(outside.wage_reduction_outside_window).to be(true)
      expect(outside.manual_ssa_review_required).to be(true)
      expect(outside.manual_ssa_review_reason_codes).to eq([ described_class::MANUAL_REASON_WAGE_REDUCTION_WINDOW ])
      expect(outside.manual_ssa_review_reasons.join).to include("3-year, 3-month, 15-day")
      expect(outside.eligible?).to be(false)
    end

    it "binds manual_ssa_review attestation to exact reason codes so a Form 8508 sign-off does not satisfy a later wage-reduction window reason" do
      admin = create(:user, role: :org_admin, organization: company.organization, company: company, name: "Payroll Admin")
      ModuleSwitch.turn_on!(company, W2cCorrectionBatch::SWITCH_KEY, actor: admin, expected_id: nil)

      batch = build_batch(
        tax_year: 2022,
        channel: "paper_ssa",
        external_ref: w2c_external_reference(original_filed_on: "2023-01-25", original_medium: "electronic", efile_required_for_original: true),
        metadata: {
          "form_8508_waiver" => { "reference" => "IRS-8508-2026-09", "approved_on" => "2026-02-10" }
        },
        items_spec: [
          {
            employee: employee,
            before: w2c_values(social_security_wages: "50000.00"),
            after: w2c_values(social_security_wages: "48000.00")
          }
        ]
      )

      service = W2c::BatchService.new(actor: admin)
      # On April 15, 2026 (cutoff date), only the Form 8508 waiver reason is active.
      travel_to(Time.utc(2026, 4, 15, 2, 0, 0)) do
        before_signoff = described_class.evaluate(batch)
        expect(before_signoff.manual_ssa_review_reason_codes).to eq([ described_class::MANUAL_REASON_FORM_8508_WAIVER ])
        expect(before_signoff.manual_ssa_review_attested).to be(false)

        batch = service.attest_manual_ssa_review!(
          batch: batch,
          attributes: {
            lock_version: batch.lock_version,
            reviewed_on: "2026-04-15",
            exception_proof_reference: "WAIVER-SIGN-OFF-1"
          }
        )

        attested_on_cutoff = described_class.evaluate(batch)
        expect(attested_on_cutoff.manual_ssa_review_attested).to be(true)
        expect(attested_on_cutoff.manual_ssa_review["reason_codes"]).to eq([ described_class::MANUAL_REASON_FORM_8508_WAIVER ])
        expect(attested_on_cutoff.eligible?).to be(true)
      end

      # One day later (April 16, 2026), the wage-reduction statutory window has expired.
      # The earlier Form 8508-only attestation must NOT satisfy the new reason code!
      travel_to(Time.utc(2026, 4, 16, 2, 0, 0)) do
        after_cutoff = described_class.evaluate(batch.reload)
        expect(after_cutoff.manual_ssa_review_reason_codes).to eq([
          described_class::MANUAL_REASON_FORM_8508_WAIVER,
          described_class::MANUAL_REASON_WAGE_REDUCTION_WINDOW
        ])
        expect(after_cutoff.manual_ssa_review_attested).to be(false)
        expect(after_cutoff.eligible?).to be(false)
        expect(after_cutoff.blockers.join).to include("Manual SSA/CPA review sign-off")

        # Re-attesting now binds both reason codes and restores eligibility.
        batch = service.attest_manual_ssa_review!(
          batch: batch,
          attributes: {
            lock_version: batch.lock_version,
            reviewed_on: "2026-04-16",
            exception_proof_reference: "CPA-MEMO-BOTH-REASONS"
          }
        )
        re_attested = described_class.evaluate(batch.reload)
        expect(re_attested.manual_ssa_review_attested).to be(true)
        expect(re_attested.manual_ssa_review["reason_codes"]).to eq([
          described_class::MANUAL_REASON_FORM_8508_WAIVER,
          described_class::MANUAL_REASON_WAGE_REDUCTION_WINDOW
        ])
        expect(re_attested.eligible?).to be(true)
      end
    end
  end
end
