# frozen_string_literal: true

require "rails_helper"
require "pdf/reader"

RSpec.describe "Digital W-9 services and 1099-NEC handoff" do
  include W9SpecHelpers

  let(:company) { create(:company) }
  let(:admin) { create(:user, role: :org_admin, company: company, organization: company.organization) }
  let(:accountant) { create(:user, role: :accountant, company: company, organization: company.organization) }
  let(:contractor) do
    create(:employee, company: company, employment_type: "contractor", contractor_type: "individual",
      first_name: "Jordan", last_name: "Synthetic", email: "jordan@example.test",
      ssn_encrypted: W9SpecHelpers::SYNTHETIC_SSN, address_line1: "1 Old Rd", city: "Tamuning",
      state: "GU", zip: "96913", w9_on_file: false)
  end

  before do
    stub_w9_fingerprint_key!
    InformationReturnThreshold.find_or_create_by!(form_type: "1099_nec", tax_year: 2026) do |t|
      t.threshold_amount = 600
      t.effective_on = Date.new(2026, 1, 1)
      t.source_url = "https://www.irs.gov/instructions/i1099mec"
    end
  end

  def sign_via_invite!(entries, typed_name: "Jordan Synthetic", signer_title: nil, target_contractor: contractor)
    ceremony = W9CeremonyVersion.where(status: "approved").first || create_approved_w9_ceremony!
    invite = W9InviteService.create!(
      company: company, employee: target_contractor, actor: admin,
      recipient_email: target_contractor.email, email_binding_confirmed: true
    ).invite
    otp = W9InviteService.send_otp!(invite: invite)
    verified = W9InviteService.verify_otp!(invite: invite, code: otp)
    built = W9PayloadBuilder.new(entries).call!
    W9SigningService.new(
      company: company, employee: target_contractor, entries: entries,
      payload_sha256: built.payload_sha256, typed_name: typed_name, signer_title: signer_title,
      ceremony_version_id: ceremony.id, invite: verified.invite,
      auth_method: "invite_email_otp", verified_at: verified.invite.otp_verified_at,
      session_ref_sha256: verified.invite.otp_session_digest,
      ip_address: "127.0.0.1", user_agent: "RSpec"
    ).call!
  end

  it "requires an admin second factor to enable hr.w9_digital" do
    TenantScope.with_company(company.id) do
      expect do
        ModuleSwitch.turn_on!(company, W9Digital::KEY, actor: admin, expected_id: nil,
          checks: { "w9_walkthrough" => "Passed" }, session_claims: { "fva" => [ 1, -1 ] })
      end.to raise_error(ModuleSwitch::StepUpRequired)

      activation = enable_w9_digital!(company, admin)
      expect(activation).to be_open
      expect(ModuleSwitch.on?(company, W9Digital::KEY)).to be(true)
    end
  end

  it "supports SSN, EIN, and ITIN with Line 3a rules and redirects foreign payees to Form W-8 / 8233" do
    ssn_res = W9PayloadBuilder.new(synthetic_w9_entries("tin_type" => "ssn", "tin" => W9SpecHelpers::SYNTHETIC_SSN)).call!
    expect(ssn_res.payload["tin_type"]).to eq("ssn")
    expect(ssn_res.payload["tin_last4"]).to eq("1010")
    expect(ssn_res.payload.to_json).not_to include(W9SpecHelpers::SYNTHETIC_SSN)
    expect(ssn_res.payload.to_json).not_to include("900431010")

    itin_res = W9PayloadBuilder.new(synthetic_w9_entries("tin_type" => "itin", "tin" => W9SpecHelpers::SYNTHETIC_ITIN)).call!
    expect(itin_res.payload["tin_type"]).to eq("itin")
    expect(itin_res.payload["tin_last4"]).to eq("3030")

    ein_res = W9PayloadBuilder.new(synthetic_w9_entries(
      "line1_name" => "Pacific Synthetic LLC",
      "line3a_tax_classification" => "llc",
      "line3a_llc_tax_code" => "P",
      "line3b_foreign_partners" => true,
      "tin_type" => "ein",
      "tin" => W9SpecHelpers::SYNTHETIC_EIN
    )).call!
    expect(ein_res.payload["tin_type"]).to eq("ein")
    expect(ein_res.payload["tin_last4"]).to eq("4567")
    expect(ein_res.payload["line3b_foreign_partners"]).to be(true)

    # Entities cannot submit SSN or ITIN.
    expect do
      W9PayloadBuilder.new(synthetic_w9_entries(
        "line3a_tax_classification" => "c_corporation", "tin_type" => "ssn", "tin" => W9SpecHelpers::SYNTHETIC_SSN
      )).call!
    end.to raise_error(W9PayloadBuilder::Invalid, /Entities on Line 3a must provide an EIN/)

    # Non-U.S. persons are redirected to Form W-8 or Form 8233.
    expect do
      W9PayloadBuilder.new(synthetic_w9_entries("us_person_certified" => false)).call!
    end.to raise_error(W9PayloadBuilder::ForeignPayeeError) do |err|
      expect(err.guidance[:code]).to eq("foreign_payee_w8_required")
      expect(err.guidance[:recommended_forms].map { |f| f[:form] }).to include("Form W-8BEN", "Form W-8BEN-E", "Form 8233")
    end
  end

  it "renders item 2 strikeout, updates 1099 readiness/fingerprint on apply, and reproduces exact original TIN after profile change" do
    TenantScope.with_company(company.id) do
      enable_w9_digital!(company, admin)
      create(:non_employee_check, :with_check_number, company: company, payee_employee: contractor, check_type: "contractor",
        payable_to: contractor.full_name, amount: 1500, tax_year: 2026, payment_date: Date.new(2026, 5, 1), printed_at: Time.current)

      before_report = Form1099NecAggregator.new(company, 2026).generate
      expect(before_report[:reportable_contractors].first[:w9_on_file]).to be(false)
      before_fp = Form1099InputsFingerprint.new(company: company, year: 2026).call

      entries = synthetic_w9_entries(
        "line1_name" => "Jordan Updated",
        "line5_address" => "200 Chalan Santo Papa",
        "line6_city" => "Hagatna",
        "line6_state" => "GU",
        "line6_zip" => "96910",
        "tin_type" => "ssn",
        "tin" => W9SpecHelpers::SYNTHETIC_SSN,
        "backup_withholding_item2_struck" => true
      )
      result = sign_via_invite!(entries, typed_name: "Jordan Updated")

      # Masked copy never contains the full TIN, and shows item 2 strikeout.
      masked_pdf = W9EvidenceCopy.new(review_request: result.review_request, actor: accountant).masked!
      masked_text = PDF::Reader.new(StringIO.new(masked_pdf)).pages.first.text
      expect(masked_text).to include("1010")
      expect(masked_text).to include("ITEM 2 CROSSED OUT")
      expect(masked_text).not_to include("900")

      # Accountant cannot apply or download agency copy.
      expect { W9ReviewDecision.new(review_request: result.review_request, actor: accountant).apply! }
        .to raise_error(W9ReviewDecision::AccessDenied)
      expect { W9EvidenceCopy.new(review_request: result.review_request, actor: accountant).agency! }
        .to raise_error(W9EvidenceCopy::AccessDenied)

      # Admin applies: updates contractor profile, sets w9_on_file=true, invalidates 1099 fingerprint.
      W9ReviewDecision.new(review_request: result.review_request, actor: admin).apply!
      contractor.reload
      expect(contractor.w9_on_file).to be(true)
      expect(contractor.last_name).to eq("Updated")
      expect(contractor.address_line1).to eq("200 Chalan Santo Papa")
      after_report = Form1099NecAggregator.new(company, 2026).generate
      expect(after_report[:reportable_contractors].first[:w9_on_file]).to be(true)
      expect(Form1099InputsFingerprint.new(company: company, year: 2026).call).not_to eq(before_fp)

      # Contractor's profile TIN later changes to a brand new SSN.
      contractor.update!(ssn_encrypted: W9SpecHelpers::SYNTHETIC_SSN_NEW)

      # Admin agency/payer copy audits BEFORE reading tin_encrypted and reproduces exact original TIN!
      call_order = []
      allow(AuditLog).to receive(:record!).and_wrap_original do |m, **kwargs|
        call_order << :audit if kwargs[:action] == "employee_w9#agency_copy"
        m.call(**kwargs)
      end
      allow_any_instance_of(EmployeeW9Submission).to receive(:read_verified_tin!).and_wrap_original do |m, *args|
        call_order << :read_tin
        m.call(*args)
      end

      agency_pdf = W9EvidenceCopy.new(review_request: result.review_request, actor: admin).agency!
      expect(call_order).to eq([ :audit, :read_tin ])

      reader = PDF::Reader.new(StringIO.new(agency_pdf))
      page1 = reader.pages[0].text
      page2 = reader.pages[1].text
      expect(page1).to include("900", "43", "1010")
      expect(page1).not_to include("2020")
      expect(page1).to include("ITEM 2 CROSSED OUT")
      expect(page2).to include("Form W-9 electronic signing record", "Yes")
    end
  end

  it "enforces the Applied For exception rule: clears w9_on_file=false when a W-9 was already on file" do
    TenantScope.with_company(company.id) do
      enable_w9_digital!(company, admin)
      contractor.update!(w9_on_file: true)
      create(:non_employee_check, :with_check_number, company: company, payee_employee: contractor, check_type: "contractor",
        payable_to: contractor.full_name, amount: 1200, tax_year: 2026, payment_date: Date.new(2026, 6, 1), printed_at: Time.current)
      before_fp = Form1099InputsFingerprint.new(company: company, year: 2026).call

      entries = synthetic_w9_entries("tin_type" => "applied_for", "tin" => nil)
      result = sign_via_invite!(entries)
      expect(result.submission.applied_for?).to be(true)
      expect(result.submission.read_verified_tin!).to be_nil

      W9ReviewDecision.new(review_request: result.review_request, actor: admin).apply!
      result.review_request.reload
      contractor.reload

      expect(result.review_request.status).to eq("applied_for_pending_tin")
      expect(result.review_request.tin_follow_up_due_on).to eq(result.submission.received_on + 60.days)
      expect(contractor.w9_on_file).to be(false)
      expect(Form1099InputsFingerprint.new(company: company, year: 2026).call).not_to eq(before_fp)
      report = Form1099NecAggregator.new(company, 2026).generate
      expect(report[:reportable_contractors].first[:w9_on_file]).to be(false)
      expect(report[:reportable_contractors].first[:compliance_issues]).to include("W-9 not on file")
    end
  end

  it "never leaks a full TIN in payloads, audit logs, serialized models, or notification emails" do
    TenantScope.with_company(company.id) do
      enable_w9_digital!(company, admin)
      captured_emails = []
      allow(PortalNotifications).to receive(:delivery_enabled?).and_return(true)
      allow(PortalNotifications::Transport).to receive(:configured?).and_return(true)
      allow(PortalNotifications::Transport).to receive(:deliver) do |payload, **|
        captured_emails << payload
        { "captured" => true }
      end

      entries = synthetic_w9_entries("tin_type" => "ein", "tin" => W9SpecHelpers::SYNTHETIC_EIN,
        "line3a_tax_classification" => "s_corporation", "line1_name" => "Guam Synthetic Corp")
      result = sign_via_invite!(entries, typed_name: "Jordan Synthetic", signer_title: "President")

      expect(result.submission.as_json.to_json).not_to include("99-1234567", "991234567")
      expect(result.submission.inspect).not_to include("99-1234567", "991234567")
      expect(W9ReviewDetails.new(result.review_request, actor: admin).detail.to_json).not_to include("99-1234567", "991234567")
      expect(captured_emails).not_to be_empty
      captured_emails.each do |mail|
        expect(mail.to_json).not_to include("99-1234567", "991234567")
      end
      AuditLog.where(company_id: company.id).find_each do |log|
        expect(log.metadata.to_json).not_to include("99-1234567", "991234567")
      end
    end
  end

  it "allows paper W-9 uploads behind hr.w9_digital + hr.signed_form_uploads without counsel approval" do
    TenantScope.with_company(company.id) do
      enable_w9_digital!(company, admin)
      enable_signed_form_uploads!(company, admin)
      # Only draft ceremony exists; real company e-sign is blocked, but paper upload succeeds!
      W9CeremonyVersion.ensure_draft!

      result = W9PaperUploadService.new(
        company: company, employee: contractor, actor: admin,
        file: synthetic_pdf_upload(filename: "contractor-paper-w9.pdf"),
        received_on: Date.current, legibility_confirmed: true
      ).call!

      expect(result.upload.form_kind).to eq("w9")
      expect(result.submission.source).to eq("paper_upload")
      expect(result.submission.signed_form_upload_id).to eq(result.upload.id)
      expect(result.review_request.status).to eq("pending")
    end
  end
end
