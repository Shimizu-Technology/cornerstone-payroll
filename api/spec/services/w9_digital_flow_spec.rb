# frozen_string_literal: true

require "rails_helper"
require "pdf/reader"

RSpec.describe "Digital W-9 services and 1099-NEC handoff" do
  include W9SpecHelpers
  include ActiveSupport::Testing::TimeHelpers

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
    args = {
      company: company, employee: target_contractor, entries: entries,
      ceremony_version_id: ceremony.id, invite: verified.invite,
      auth_method: "invite_email_otp", session_ref_sha256: verified.invite.otp_session_digest,
      ip_address: "127.0.0.1", user_agent: "RSpec"
    }
    preview = W9SigningService.new(**args).preview!
    W9SigningService.new(**args, payload_sha256: preview.fetch(:payload_sha256), preview_token: preview.fetch(:preview_token),
      typed_name: typed_name, signer_title: signer_title).call!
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
      expect(masked_text.gsub(/\s/, "")).to include("1010")
      expect(masked_text).to include("ITEM 2 CROSSED OUT")
      expect(masked_text.gsub(/\s/, "")).not_to include("899431010")

      # Accountant cannot apply or download agency copy.
      expect { W9ReviewDecision.new(review_request: result.review_request, actor: accountant).apply! }
        .to raise_error(W9ReviewDecision::AccessDenied)
      expect { W9EvidenceCopy.new(review_request: result.review_request, actor: accountant).agency! }
        .to raise_error(W9EvidenceCopy::AccessDenied)

      # Admin applies: updates contractor profile, sets w9_on_file=true, invalidates 1099 fingerprint.
      W9ReviewDecision.new(review_request: result.review_request, actor: admin).apply!(name: { first_name: "Jordan", last_name: "Updated" })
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
      allow(EmployeeTaxIdHistory).to receive(:read_w9_tin).and_wrap_original do |m, *args, **kwargs|
        call_order << :read_tin
        m.call(*args, **kwargs)
      end

      agency_pdf = W9EvidenceCopy.new(review_request: result.review_request, actor: admin).agency!
      expect(call_order).to eq([ :audit, :read_tin ])

      reader = PDF::Reader.new(StringIO.new(agency_pdf))
      page1 = reader.pages[0].text
      page2 = reader.pages[1].text
      expect(page1.gsub(/\s/, "")).to include("899431010")
      expect(page1).not_to include("2020")
      expect(page1).to include("ITEM 2 CROSSED OUT")
      expect(page2).to include("Form W-9 electronic signing record", "Yes")
    end
  end

  it "enforces the Applied For exception rule: clears w9_on_file=false when a W-9 was already on file" do
    TenantScope.with_company(company.id) do
      enable_w9_digital!(company, admin)
      EmployeeDocumentReadiness.seed_new_hire!(employee: contractor, actor: admin)
      complete = sign_via_invite!(synthetic_w9_entries)
      W9ReviewDecision.new(review_request: complete.review_request, actor: admin).apply!
      contractor.reload
      create(:non_employee_check, :with_check_number, company: company, payee_employee: contractor, check_type: "contractor",
        payable_to: contractor.full_name, amount: 1200, tax_year: 2026, payment_date: Date.new(2026, 6, 1), printed_at: Time.current)
      before_fp = Form1099InputsFingerprint.new(company: company, year: 2026).call

      entries = synthetic_w9_entries("tin_type" => "applied_for", "tin" => nil,
        "line1_name" => "Changed Synthetic", "line2_business_name" => "Synthetic DBA", "line5_address" => "200 New Rd")
      result = sign_via_invite!(entries)
      expect(result.submission.applied_for?).to be(true)
      expect(result.submission.w9_tin_key).to be_nil
      expect(W9ReviewDetails.new(result.review_request, actor: admin).detail[:comparison]).to eq([
        { label: "W-9 on file", before: "Yes", after: "No" },
        { label: "Signed contractor tax form", before: "Verified", after: "Missing" }
      ])
      filing_profile = contractor.slice(:first_name, :last_name, :business_name, :address_line1, :city, :state, :zip)
      filing_tin = contractor.form_1099_tin

      W9ReviewDecision.new(review_request: result.review_request, actor: admin).apply!
      result.review_request.reload
      contractor.reload

      expect(result.review_request.status).to eq("applied_for_pending_tin")
      expect(result.review_request.tin_follow_up_due_on).to eq(result.submission.received_on + 60.days)
      expect(contractor.w9_on_file).to be(false)
      expect(contractor.slice(*filing_profile.keys)).to eq(filing_profile)
      expect(contractor.form_1099_tin).to eq(filing_tin)
      expect(contractor.employee_document_requirements.sole).to have_attributes(status: "missing", employee_w9_submission_id: nil)
      expect(W9ReviewDetails.new(result.review_request, actor: admin).detail[:comparison]).to be_empty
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
  it "draws every full ITIN and EIN digit in its own 14.4-point box" do
    [
      [ "itin", W9SpecHelpers::SYNTHETIC_ITIN, [ 417.6, 432, 446.4, 475.2, 489.6, 518.4, 532.8, 547.2, 561.6 ] ],
      [ "ein", W9SpecHelpers::SYNTHETIC_EIN, [ 417.6, 432, 460.8, 475.2, 489.6, 504, 518.4, 532.8, 547.2 ] ]
    ].each do |type, tin, expected_left_edges|
      renderer = W9OfficialPdf.new(payload: { "tin_type" => type }, signed_on: Date.current, typed_name: "Synthetic Contractor",
        agency: { tin: tin })
      boxes = []
      allow(renderer).to receive(:draw_text_box) do |_pdf, (left, _, right, _), digit, **|
        boxes << [ left.round(1), (right - left).round(1), digit ]
      end
      renderer.send(:draw_tin, nil, W9FormEdition.current.field_map)
      expect(boxes).to eq(expected_left_edges.zip([ 14.4 ] * 9, W9TinFingerprint.digits(tin).chars))
    end
  end

  it "uses one protected TIN version per worker and keeps the original requester on the agency copy" do
    TenantScope.with_company(company.id) do
      enable_w9_digital!(company, admin)
      company.update!(name: "Synthetic Original Payer")
      original = sign_via_invite!(synthetic_w9_entries)
      company.update!(name: "Synthetic Renamed Payer")
      repeated = sign_via_invite!(synthetic_w9_entries)
      revised = sign_via_invite!(synthetic_w9_entries("tin" => W9SpecHelpers::SYNTHETIC_SSN_NEW))

      expect(original.submission.w9_tin_key).to eq(repeated.submission.w9_tin_key)
      expect(original.submission.w9_tin_key).not_to eq(revised.submission.w9_tin_key)
      expect(original.submission).not_to respond_to(:read_verified_tin!)
      expect(EmployeeTaxIdHistory).not_to respond_to(:read_w9_tin)
      pdf = W9EvidenceCopy.new(review_request: original.review_request, actor: admin).agency!
      reader = PDF::Reader.new(StringIO.new(pdf))
      expect(reader.pages.first.text).to include("Synthetic Original Payer")
      expect(reader.pages.map(&:text).join).not_to include("Synthetic Renamed Payer")
    end
  end

  it "stops both authorized TIN reads when the pre-read audit fails" do
    TenantScope.with_company(company.id) do
      enable_w9_digital!(company, admin)
      signed = sign_via_invite!(synthetic_w9_entries)
      allow(AuditLog).to receive(:record!).and_raise(ActiveRecord::RecordInvalid)
      expect(EmployeeTaxIdHistory).not_to receive(:read_w9_tin)

      expect { W9EvidenceCopy.new(review_request: signed.review_request, actor: admin).agency! }
        .to raise_error(ActiveRecord::RecordInvalid)
      expect { W9ReviewDecision.new(review_request: signed.review_request, actor: admin).apply! }
        .to raise_error(ActiveRecord::RecordInvalid)
      expect(signed.review_request.reload.status).to eq("pending")
      expect(contractor.reload.w9_on_file?).to be(false)
    end
  end

  it "requires the exact unexpired preview and rechecks the mailbox and session after taking the locks" do
    TenantScope.with_company(company.id) do
      enable_w9_digital!(company, admin)
      ceremony = create_approved_w9_ceremony!
      invite = W9InviteService.create!(company: company, employee: contractor, actor: admin,
        recipient_email: contractor.email, email_binding_confirmed: true).invite
      code = W9InviteService.send_otp!(invite: invite)
      W9InviteService.verify_otp!(invite: invite, code: code)
      args = { company: company, employee: contractor, entries: synthetic_w9_entries, invite: invite,
        auth_method: "invite_email_otp", session_ref_sha256: invite.otp_session_digest,
        ip_address: "127.0.0.1", user_agent: "RSpec" }
      first = W9SigningService.new(**args).preview!
      sign_args = { **args, payload_sha256: first[:payload_sha256], preview_token: first[:preview_token], typed_name: "Jordan Synthetic" }

      # A stored preview is bound to the wording returned with it.
      replacement = W9CeremonyVersion.create!(version: "replacement-wording", form_revision: ceremony.form_revision,
        certification_text: ceremony.certification_text, program_notice: "Updated electronic signing notice.",
        status: "approved", approved_at: Time.current, approval_reference: "SYNTHETIC-APPROVAL",
        drt_confirmed_at: Time.current, drt_confirmation_reference: "SYNTHETIC-DRT")
      expect { W9SigningService.new(**sign_args, ceremony_version_id: replacement.id).call! }
        .to raise_error(W9SigningService::PayloadMismatch)
      travel W9Digital::PREVIEW_LIFETIME + 1.second do
        expect { W9SigningService.new(**sign_args, ceremony_version_id: ceremony.id).call! }
          .to raise_error(W9SigningService::PayloadMismatch)
      end

      second = W9SigningService.new(**args, ceremony_version_id: ceremony.id).preview!
      sign_args[:preview_token] = second[:preview_token]
      invite_stale = EmployeeW9Invite.find(invite.id)
      invite.update!(otp_verified_at: 31.minutes.ago)
      expect { W9SigningService.new(**sign_args.merge(invite: invite_stale), ceremony_version_id: ceremony.id).call! }
        .to raise_error(W9InviteService::VerificationRequired)
      invite.update!(otp_verified_at: Time.current)
      stale = Employee.find(contractor.id)
      contractor.update!(email: "different@example.test")
      expect(invite.reload.status).to eq("revoked")
      expect(AuditLog.where(action: "employee_w9#invites_revoked_after_email_change").exists?).to be(true)
      expect { W9SigningService.new(**sign_args.merge(employee: stale, invite: invite_stale), ceremony_version_id: ceremony.id).call! }
        .to raise_error(W9InviteService::Expired)
      expect(EmployeeW9Submission.count).to eq(0)
    end
  end

  it "retains both step events written from stale invite instances" do
    TenantScope.with_company(company.id) do
      enable_w9_digital!(company, admin)
      create_approved_w9_ceremony!
      invite = W9InviteService.create!(company: company, employee: contractor, actor: admin,
        recipient_email: contractor.email, email_binding_confirmed: true).invite
      stale = EmployeeW9Invite.find(invite.id)
      invite.append_access_event!(event: "step_viewed", step: "identity")
      stale.append_access_event!(event: "step_viewed", step: "tin")
      expect(invite.reload.access_events.filter_map { |event| event["step"] }).to eq(%w[identity tin])
    end
  end

  it "keeps the OTP attempt count across resends and resets it after verification" do
    TenantScope.with_company(company.id) do
      enable_w9_digital!(company, admin)
      create_approved_w9_ceremony!
      invite = W9InviteService.create!(company: company, employee: contractor, actor: admin,
        recipient_email: contractor.email, email_binding_confirmed: true).invite
      code = W9InviteService.send_otp!(invite: invite)
      wrong_code = code == "000000" ? "000001" : "000000"
      expect { W9InviteService.verify_otp!(invite: invite, code: wrong_code) }.to raise_error(W9InviteService::Error, /4 attempts/)
      travel(W9Digital::OTP_RESEND_COOLDOWN + 1.second) do
        code = W9InviteService.send_otp!(invite: invite)
        expect(invite.reload.otp_attempts).to eq(1)
        W9InviteService.verify_otp!(invite: invite, code: code)
        expect(invite.reload.otp_attempts).to eq(0)
      end
    end
  end

  [
    [ "Juan", "San Nicolas", nil, " JUAN  San Nicolas " ],
    [ "Marta", "De La Cruz", nil, "Marta De La Cruz" ],
    [ "Jose", "Cruz", "JR", "Jose Cruz Jr." ],
    [ "Jose", "Cruz", "JR", "Jose Cruz, Jr." ],
    [ "Avery", "Synthetic", "III", "Avery Synthetic, III" ]
  ].each do |first, surname, suffix, line1|
    it "preserves existing name fields for #{line1.strip}" do
      TenantScope.with_company(company.id) do
        enable_w9_digital!(company, admin)
        contractor.update!(first_name: first, last_name: surname, name_suffix: suffix)
        signed = sign_via_invite!(synthetic_w9_entries("line1_name" => line1))
        expect(W9ReviewDetails.new(signed.review_request, actor: admin).detail[:proposed_name]).to be_nil
        W9ReviewDecision.new(review_request: signed.review_request, actor: admin).apply!
        expect(contractor.reload).to have_attributes(first_name: first, middle_name: nil, last_name: surname, name_suffix: suffix)
      end
    end
  end

  it "requires staff to confirm a changed compound surname and suffix in separate fields" do
    TenantScope.with_company(company.id) do
      enable_w9_digital!(company, admin)
      signed = sign_via_invite!(synthetic_w9_entries("line1_name" => "Jose De La Cruz, Jr."))
      expect(W9ReviewDetails.new(signed.review_request, actor: admin).detail[:proposed_name])
        .to include("first_name" => "Jordan", "last_name" => "Synthetic")
      review = W9ReviewDecision.new(review_request: signed.review_request, actor: admin)
      expect { review.apply! }.to raise_error(W9ReviewDecision::Invalid, /Confirm/)
      expect { review.apply!(name: { first_name: "Jose De La", last_name: "Jr." }) }.to raise_error(W9ReviewDecision::Invalid, /suffix/)
      review.apply!(name: { first_name: "Jose", last_name: "De La Cruz", name_suffix: "JR" })
      expect(contractor.reload).to have_attributes(first_name: "Jose", last_name: "De La Cruz", name_suffix: "JR")
    end
  end

  it "uses the sole proprietor's Line 1 for an EIN and closes existing taxpayer ID follow-ups" do
    TenantScope.with_company(company.id) do
      enable_w9_digital!(company, admin)
      waiting = sign_via_invite!(synthetic_w9_entries("tin_type" => "applied_for", "tin" => nil))
      W9ReviewDecision.new(review_request: waiting.review_request, actor: admin).apply!
      expect(EmployeeW9ReviewRequest.applied_for_follow_up.ids).to include(waiting.review_request.id)
      completed = sign_via_invite!(synthetic_w9_entries("tin_type" => "ein", "tin" => W9SpecHelpers::SYNTHETIC_EIN,
        "line2_business_name" => "Synthetic DBA"))
      # The EIN replaces the SSN on file, so Apply needs a tick and a reason (W9ApplyGuards).
      expect { W9ReviewDecision.new(review_request: completed.review_request, actor: admin).apply! }
        .to raise_error(W9ReviewDecision::Invalid, /replaces the taxpayer ID ending \d{4} with one ending \d{4}/)
      W9ReviewDecision.new(review_request: completed.review_request, actor: admin)
        .apply!(tin_replacement: { confirmed: true, reason: "Contractor now files as a business" })

      expect(contractor.reload).to have_attributes(business_name: "Jordan Synthetic", contractor_type: "business")
      expect(contractor.form_1099_tin[:type]).to eq("EIN")
      expect(EmployeeW9ReviewRequest.applied_for_follow_up.ids).not_to include(waiting.review_request.id)
    end
  end

  it "verifies the new-hire contractor tax requirement with the applied submission" do
    TenantScope.with_company(company.id) do
      enable_w9_digital!(company, admin)
      EmployeeDocumentReadiness.seed_new_hire!(employee: contractor, actor: admin)
      period = create(:pay_period, company: company, start_date: Date.current, end_date: Date.current + 6.days,
        pay_date: Date.current + 7.days)
      create(:payroll_item, pay_period: period, employee: contractor, employment_type: "contractor", gross_pay: 100)

      expect { EmployeeDocumentReadiness.require_payroll_ready!(period) }
        .to raise_error(EmployeeDocumentReadiness::BlockedError, /Signed contractor tax form/)
      signed = sign_via_invite!(synthetic_w9_entries)
      W9ReviewDecision.new(review_request: signed.review_request, actor: admin).apply!
      expect { EmployeeDocumentReadiness.require_payroll_ready!(period) }.not_to raise_error
      expect(contractor.employee_document_requirements.sole).to have_attributes(
        status: "verified", employee_w9_submission_id: signed.submission.id
      )
    end
  end

  it "preserves a committed W-9 PDF if a cleanup intent exists for its key" do
    cleanup = TenantScope.with_company(company.id) do
      enable_w9_digital!(company, admin)
      signed = sign_via_invite!(synthetic_w9_entries)
      PortalUploadCleanup.create!(company_id: company.id, file_key: signed.submission.pdf_storage_key)
    end
    storage = instance_double(R2StorageService)
    allow(R2StorageService).to receive(:new).and_return(storage)
    expect(storage).not_to receive(:delete)

    PortalUploadCleanupJob.perform_now(cleanup.id)

    TenantScope.with_company(company.id) do
      expect(cleanup.reload.completed_at).to be_present
    end
  end

  it "rolls back the paper scan and deletes its object when review creation fails, then accepts a retry" do
    TenantScope.with_company(company.id) do
      enable_w9_digital!(company, admin)
      enable_signed_form_uploads!(company, admin)
      storage = instance_double(R2StorageService)
      keys = []
      allow(storage).to receive(:upload_immutable_private) { |key, _bytes, **| keys << key }
      allow(storage).to receive(:delete)
      service = -> {
        W9PaperUploadService.new(company: company, employee: contractor, actor: admin, storage: storage,
          file: synthetic_pdf_upload, received_on: Date.current, legibility_confirmed: true)
      }
      allow(EmployeeW9ReviewRequest).to receive(:create!).and_raise(ActiveRecord::RecordInvalid)
      expect { service.call.call! }.to raise_error(ActiveRecord::RecordInvalid)
      expect(EmployeeSignedFormUpload.where(employee_id: contractor.id)).to be_empty
      expect(EmployeeW9Submission.where(employee_id: contractor.id)).to be_empty
      expect(storage).to have_received(:delete).with(keys.sole)
      allow(EmployeeW9ReviewRequest).to receive(:create!).and_call_original
      result = service.call.call!
      profile = W9ReviewDetails.new(result.review_request, actor: admin).detail.fetch(:paper_profile)
      expect(profile).to include(name: "Jordan Synthetic", masked_tin: "***-**-1010")
      decision = W9ReviewDecision.new(review_request: result.review_request, actor: admin)
      expect { decision.apply! }.to raise_error(W9ReviewDecision::Invalid, /matches the signed scan/)
      contractor.update!(address_line1: "2 New Road")
      expect { decision.apply!(profile_matches_scan: true, profile_version: profile[:version]) }
        .to raise_error(W9ReviewDecision::Invalid, /matches the signed scan/)
      decision.apply!(profile_matches_scan: true, profile_version: W9ReviewIdentity.paper_profile(contractor.reload)[:version])
      expect(contractor.reload.w9_on_file?).to be(true)
    end
  end

  it "revalidates a stale staff actor on invite, apply and reject" do
    TenantScope.with_company(company.id) do
      enable_w9_digital!(company, admin)
      signed = sign_via_invite!(synthetic_w9_entries)
      stale = User.find(admin.id)
      admin.update!(role: :accountant)
      decision = W9ReviewDecision.new(review_request: signed.review_request, actor: stale)

      expect { decision.apply! }.to raise_error(W9ReviewDecision::AccessDenied)
      expect { W9ReviewDecision.new(review_request: signed.review_request, actor: stale).reject!(reason: "tin_mismatch") }
        .to raise_error(W9ReviewDecision::AccessDenied)
      admin.update!(role: :client, client_access_level: "viewer")
      expect do
        W9InviteService.create!(company: company, employee: contractor, actor: stale,
          recipient_email: contractor.email, email_binding_confirmed: true)
      end.to raise_error(W9InviteService::AccessDenied)
    end
  end
end
