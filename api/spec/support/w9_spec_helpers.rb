# frozen_string_literal: true

module W9SpecHelpers
  SYNTHETIC_SSN = "899-43-1010"
  SYNTHETIC_SSN_NEW = "899-43-2020"
  DEMO_SYNTHETIC_SSN = "900-43-1010"
  SYNTHETIC_ITIN = "900-70-3030"
  SYNTHETIC_EIN = "99-1234567"
  SYNTHETIC_EIN_NEW = "99-7654321"

  def stub_w9_fingerprint_key!
    allow(Rails.application.credentials).to receive(:[]).and_call_original
    allow(Rails.application.credentials).to receive(:[]).with(:W9_TIN_FINGERPRINT_KEY_V1).and_return("synthetic-w9-spec-fingerprint-key")
    allow(Rails.application.credentials).to receive(:[]).with(:W9_OTP_HMAC_KEY).and_return("synthetic-w9-spec-otp-hmac-key")
  end

  def second_factor_claims(actor = nil)
    { "sub" => actor&.clerk_id || "spec_admin", "iat" => Time.current.to_i, "fva" => [ 0, 1 ], "two_factor_enabled" => true }
  end

  def enable_w9_digital!(company, actor)
    latest = CompanyModuleSwitch.where(company: company, key: W9Digital::KEY).order(id: :desc).first
    return latest if latest&.open?

    ModuleSwitch.turn_on!(
      company,
      W9Digital::KEY,
      actor: actor,
      expected_id: latest&.id,
      checks: { "w9_walkthrough" => "Passed in synthetic spec" },
      session_claims: second_factor_claims(actor)
    )
  end

  def enable_signed_form_uploads!(company, actor)
    latest = CompanyModuleSwitch.where(company: company, key: EmployeeSignedFormUpload::SWITCH_KEY).order(id: :desc).first
    return latest if latest&.open?

    ModuleSwitch.turn_on!(
      company,
      EmployeeSignedFormUpload::SWITCH_KEY,
      actor: actor,
      expected_id: latest&.id,
      checks: {
        "upload_walkthrough" => "Passed",
        "r2_private_bucket" => "Verified",
        "r2_no_overwrite_412" => "Verified"
      },
      session_claims: second_factor_claims(actor)
    )
  end

  def create_approved_w9_ceremony!(version: "2024-03-approved-#{SecureRandom.hex(4)}")
    edition = W9FormEdition.current
    W9CeremonyVersion.create!(
      version: version,
      form_revision: edition.revision,
      certification_text: edition.certification_text,
      program_notice: edition.draft_program_notice,
      status: "approved",
      approved_at: Time.current,
      approval_reference: "COUNSEL-12C-APPROVED",
      drt_confirmed_at: Time.current,
      drt_confirmation_reference: "DRT-GUAM-W9-OK"
    )
  end

  def create_in_house_w9_ceremony!(**overrides)
    edition = W9FormEdition.current
    W9CeremonyVersion.create!(
      version: "2024-03-in-house-#{SecureRandom.hex(4)}", form_revision: edition.revision,
      certification_text: edition.certification_text, program_notice: edition.draft_program_notice,
      status: "approved", approved_at: Time.current, approval_reference: "SYNTHETIC-IN-HOUSE-APPROVAL",
      in_house_position_at: Time.current, in_house_position_reference: "SYNTHETIC-POSITION", **overrides
    )
  end

  # Opens an emailed link the way the page does. Returns the link session digest.
  def open_w9_link!(invite)
    EmployeeW9Invite.digest_token(W9InviteService.exchange!(invite: invite, token_digest: invite.token_digest))
  end

  def send_w9_code!(invite)
    W9InviteService.send_otp!(invite: invite, exchange_digest: open_w9_link!(invite))
  end

  def verify_w9_code!(invite, code)
    W9InviteService.verify_otp!(invite: invite, exchange_digest: open_w9_link!(invite), code: code)
  end

  def synthetic_w9_entries(overrides = {})
    {
      "line1_name" => "Jordan Synthetic",
      "line2_business_name" => nil,
      "line3a_tax_classification" => "individual_sole_proprietor",
      "line3a_llc_tax_code" => nil,
      "line3a_other_description" => nil,
      "line3b_foreign_partners" => false,
      "line4_exempt_payee_code" => nil,
      "line4_fatca_exemption_code" => nil,
      "line5_address" => "100 Marine Corps Dr",
      "line6_city" => "Hagatna",
      "line6_state" => "GU",
      "line6_zip" => "96910",
      "line7_account_numbers" => nil,
      "tin_type" => "ssn",
      "tin" => SYNTHETIC_SSN,
      "backup_withholding_item2_struck" => false,
      "us_person_certified" => true
    }.merge(overrides.stringify_keys)
  end

  def synthetic_pdf_upload(filename: "signed-w9.pdf", content: "%PDF-1.4\n1 0 obj\n<<>>\nendobj\ntrailer\n<<>>\n%%EOF\n")
    Tempfile.new([ "w9-scan", File.extname(filename) ], binmode: true).then do |tmp|
      tmp.write(content)
      tmp.rewind
      Rack::Test::UploadedFile.new(tmp.path, "application/pdf", true, original_filename: filename)
    end
  end
end
