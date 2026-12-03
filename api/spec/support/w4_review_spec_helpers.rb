# frozen_string_literal: true

module W4ReviewSpecHelpers
  def enable_w4_review!(company, admin)
    ModuleSwitch.turn_on!(company, "hr.w4_summary", actor: admin, expected_id: nil)
    ModuleSwitch.turn_on!(company, "hr.w4_digital", actor: admin, expected_id: nil,
      checks: { "staff_script" => "Synthetic walkthrough passed" },
      session_claims: { "sub" => admin.clerk_id, "iat" => Time.current.to_i, "fva" => [ 0, 1 ], "two_factor_enabled" => true })
  end

  def paper_w4(received_on: "2026-02-01", **overrides)
    {
      filing_status: "married", w4_form_version: 2026, w4_signed_on: received_on, received_on: received_on,
      w4_original_holder: "client_office", w4_original_location: "Synthetic filing cabinet"
    }.merge(overrides)
  end

  def synthetic_w4_signature!(employee:, user:, link:, ceremony:, signed_on: "2026-02-01", **overrides)
    signed_at = Time.iso8601("#{signed_on}T09:00:00+10:00")
    entries = {
      first_name: employee.first_name, last_name: employee.last_name, address_line1: employee.address_line1,
      city: employee.city, state: employee.state, zip: employee.zip,
      ssn_last4: employee.ssn_last_four, ssn_fingerprint: W4SsnFingerprint.compute(employee.ssn_encrypted),
      ssn_fingerprint_key_version: 1, filing_status: "married", w4_step2_multiple_jobs: true, additional_withholding: 25
    }
    EmployeeW4Signature.create!({
      company: employee.company, employee: employee, user: user, employee_account_link: link, ceremony_version: ceremony,
      form_year: 2026, form_template_sha256: W4FormEdition.fetch(2026).template_sha256, payload: entries,
      ssn_matched_record: true, typed_name: employee.full_name, signed_at: signed_at, received_on: signed_at.in_time_zone("Guam").to_date,
      ip_address: "192.0.2.80", user_agent: "Synthetic browser", session_ref_sha256: Digest::SHA256.hexdigest("synthetic-session"),
      second_factor_verified_at: signed_at - 1.minute, visited_steps: { "review" => (signed_at - 1.minute).iso8601 },
      pdf_storage_key: "w4/spec/#{SecureRandom.uuid}.pdf", pdf_sha256: Digest::SHA256.hexdigest("synthetic-masked-pdf"),
      renderer_version: W4OfficialPdf::VERSION
    }.merge(overrides))
  end

  def e_signed_w4_evidence!(employee, signed_on:)
    stub_w4_fingerprint_key!
    company = employee.company
    signer = create(:user, company: company, organization: company.organization, role: :portal_employee)
    link = EmployeeAccountLink.create!(company: company, employee: employee, user: signer, status: "active")
    ceremony = W4CeremonyVersion.create!(company: company, version: "synthetic-spec", text: "Synthetic ceremony")
    synthetic_w4_signature!(employee: employee, user: signer, link: link, ceremony: ceremony, signed_on: signed_on)
  end

  # Agency elections must point at the letter that appended them.
  def agency_letter_evidence!(employee, source:, effective_on:, recorded_by:)
    effective_on = effective_on.to_date
    release = source == "agency_release"
    letter = EmployeeWithholdingLetter.create!(company: employee.company, employee: employee, recorded_by: recorded_by,
      agency: "drt", letter_type: release ? "release" : "lock_in", outcome: "election_appended", reference: "TEST-LETTER",
      filing_status: (release ? nil : "single"), adjustments: (release ? nil : {}),
      letter_date: effective_on - 10, received_on: effective_on - 7, begin_on: effective_on, effective_on: effective_on)
    { employee_withholding_letter_id: letter.id, receipt_method: "agency_letter", received_on: letter.received_on }
  end

  def stub_w4_fingerprint_key!
    allow(Rails.application.credentials).to receive(:[]).and_call_original
    allow(Rails.application.credentials).to receive(:[]).with(:W4_SSN_FINGERPRINT_KEY_V1).and_return("synthetic-w4-spec-fingerprint-key")
  end
end
