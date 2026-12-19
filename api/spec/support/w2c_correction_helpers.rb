# frozen_string_literal: true

# Fixtures for W-2c correction batch specs.
module W2cCorrectionHelpers
  def w2c_values(overrides = {})
    {
      "first_name" => "Ana",
      "last_name" => "Reyes",
      "wages_tips_other_comp" => "50000.00",
      "guam_income_tax_withheld" => "4000.00",
      "social_security_wages" => "50000.00",
      "social_security_tax_withheld" => "3100.00",
      "medicare_wages_tips" => "50000.00",
      "medicare_tax_withheld" => "725.00",
      "box12" => { "D" => "1500.00" },
      "box13" => { "retirement_plan" => true }
    }.merge(overrides.transform_keys(&:to_s))
  end

  def w2c_original_record(company, agency:, tax_year: 2025, status: "accepted", confirmation: nil)
    PayrollFilingRecord.create!(
      company: company,
      filing_type: "w2_gu_w3_ss",
      agency: agency,
      tax_year: tax_year,
      status: status,
      submitted_at: Time.utc(tax_year + 1, 1, 20),
      confirmation_number: confirmation || "ORIG-#{agency.upcase}-#{SecureRandom.hex(3)}",
      source_fingerprint: "a" * 64
    )
  end

  def w2c_amendment_record(company, parent:, status: "accepted")
    PayrollFilingRecord.create!(
      company: company,
      filing_type: "w2_gu_w3_ss",
      agency: parent.agency,
      tax_year: parent.tax_year,
      filing_kind: "amendment",
      supersedes_filing_record: parent,
      effective_baseline_filing_record: parent,
      sequence_number: parent.amendment? ? parent.sequence_number + 1 : 1,
      lineage_preserved: true,
      status: status,
      submitted_at: Time.utc(parent.tax_year + 1, 6, 1),
      confirmation_number: "AMEND-#{SecureRandom.hex(3)}",
      source_fingerprint: "b" * 64
    )
  end

  def w2c_external_reference(overrides = {})
    {
      "provider_label" => "Prior payroll provider",
      "confirmation_number" => "EXT-12345",
      "original_filed_on" => "2026-01-28",
      "original_medium" => "electronic",
      "efile_required_for_original" => true
    }.merge(overrides.transform_keys(&:to_s))
  end

  # Writes a filed batch directly, as p1.05 will once the agency accepts.
  def w2c_filed_batch!(company, employee:, before:, after:, before_ssn:, after_ssn: nil, agencies: %w[ssa drt], filing_records: {}, tax_year: 2025)
    actor = User.find_by(organization_id: company.organization_id) || create(:user, organization: company.organization, company: company)
    batch = W2cCorrectionBatch.create!(
      company: company,
      tax_year: tax_year,
      sequence_number: W2cCorrectionBatch.next_sequence_number(company_id: company.id, tax_year: tax_year),
      target_agencies: agencies,
      status: "draft",
      reason_summary: "Prior accepted correction",
      ssa_external_original_reference: agencies.include?("ssa") ? w2c_external_reference : nil,
      drt_external_original_reference: agencies.include?("drt") ? w2c_external_reference("efile_required_for_original" => nil).compact : nil
    )
    W2cCorrectionItem.create!(
      company: company, w2c_correction_batch: batch, employee: employee,
      before_ssn: before_ssn, after_ssn: after_ssn, before_values: before, after_values: after
    )
    batch.update!(
      status: "filed",
      baseline_verified_at: 1.day.ago, baseline_verified_by: actor,
      reviewed_at: 1.day.ago, reviewed_by: actor,
      ssa_original_complete_verified: agencies.include?("ssa"),
      ssa_original_complete_metadata: agencies.include?("ssa") ? { "verified_on" => "2026-02-01", "reference_or_note" => "BSO" } : {},
      ssa_filing_record: filing_records["ssa"],
      drt_filing_record: filing_records["drt"],
      inputs_fingerprint: batch.compute_inputs_fingerprint
    )
    batch
  end
end

RSpec.configure do |config|
  config.include W2cCorrectionHelpers
end
