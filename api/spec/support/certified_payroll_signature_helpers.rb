# frozen_string_literal: true

# CP-1.7 fixtures: certifying officials, Clerk session claims and signature
# rows. Synthetic data only (example.test addresses, 555 phone numbers).
module CertifiedPayrollSignatureHelpers
  OFFICIAL_PHONE = "(671) 555-0100"
  OFFICIAL_EMAIL = "certifying.official@example.test"
  OFFICIAL_TITLE = "Payroll Manager"

  # A designation written straight to the table (no Clerk lookup).
  def designate_official!(company, user, actor: user, title: OFFICIAL_TITLE)
    CertifiedPayrollCertifyingOfficial.create!(company: company, user: user, title: title, phone: OFFICIAL_PHONE,
      email: OFFICIAL_EMAIL, designated_at: Time.current, designated_by: actor)
  end

  # A Clerk session token payload: fva [first factor age, second factor age] in minutes, -1 when never verified.
  def session_claims(user, fva: [ 1, 1 ], two_factor_enabled: true, **extra)
    { "sub" => user.clerk_id, "sid" => "sess_#{user.clerk_id}", "iat" => Time.current.to_i, "nbf" => Time.current.to_i - 10,
      "fva" => fva, "two_factor_enabled" => two_factor_enabled }.merge(extra.stringify_keys)
  end

  def ready_report!(report, actor)
    CertifiedPayroll::Reports.mark_ready!(report: report, actor: actor, expected_version: report.reload.version).reload
  end

  # What the signing step sends for a report: the ceremony as shown and the official's entries.
  def sign_params(report, user, official, box5: nil, **overrides)
    boxes = CertifiedPayroll::SigningCeremony.default_boxes(report)
    { version: report.reload.version, ceremony_version: CertifiedPayroll::SigningCeremony::VERSION,
      ceremony_digest: CertifiedPayroll::SigningCeremony::DIGEST, typed_name: user.name, title: official.title,
      box5: box5.nil? ? boxes[4] : box5, attested: true }.merge(overrides)
  end

  def ceremony_for(report, user, claims: session_claims(user), storage: R2StorageService.new)
    CertifiedPayroll::SigningCeremony.new(report: report, actor: user, session_claims: claims, ip_address: "203.0.113.7",
      user_agent: "RSpec", storage: storage)
  end

  # A signature row inserted directly (database guard specs): valid for a ready report and an active designation.
  def raw_signature!(report:, official:, **attributes)
    CertifiedPayrollSignature.create!(signature_row_attributes(report, official, **attributes))
  end

  def signature_row_attributes(report, official, **attributes)
    boxes = [ true, true, true, false, false, true ]
    payload = CertifiedPayrollSignature.canonical_payload("report_id" => report.id, "snapshot_sha256" => report.snapshot_sha256)
    {
      company_id: report.company_id, report: report, certifying_official: official, signer_user_id: official.user_id,
      signing_method: "electronic", ceremony_version: CertifiedPayroll::SigningCeremony::VERSION,
      ceremony_digest: CertifiedPayroll::SigningCeremony::DIGEST, payload: payload,
      payload_sha256: CertifiedPayrollSignature.digest_for(payload), snapshot_sha256: report.snapshot_sha256,
      session_ref_sha256: "c" * 64, auth_level: "second_factor", second_factor_verified_at: 2.minutes.ago,
      signer_typed_name: official.user.name, signer_title: official.title, signer_phone: official.phone, signer_email: official.email,
      statement_boxes: boxes, box5_fringe_benefits: false, box5_confirmed: true, form_version: "wh347_2025_01",
      form_template_sha256: CertifiedPayroll::ReportFormats.fetch("wh347_2025_01").template_sha256, renderer_version: "spec",
      pdf_storage_key: "certified_payroll/spec/#{SecureRandom.uuid}.pdf", pdf_sha256: "d" * 64, pdf_content_type: "application/pdf",
      pdf_byte_size: 100, signed_at: Time.current, ip_address: "203.0.113.7"
    }.merge(attributes)
  end

  # Signs a ready report the short way (a direct signature row), for specs about what happens after signing.
  def sign_report_directly!(report, signer)
    official = CertifiedPayrollCertifyingOfficial.active.find_by(company_id: report.company_id, user_id: signer.id) ||
      designate_official!(report.company, signer)
    raw_signature!(report: report.reload, official: official)
    report.update!(status: "signed")
    report
  end

  def uploaded_scan(bytes, filename: "signed.pdf", content_type: "application/pdf")
    file = Tempfile.new([ "scan", File.extname(filename) ])
    file.binmode
    file.write(bytes)
    file.rewind
    Rack::Test::UploadedFile.new(file.path, content_type, true, original_filename: filename)
  end
end

RSpec.configure { |config| config.include CertifiedPayrollSignatureHelpers }
