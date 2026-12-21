# frozen_string_literal: true

require "rails_helper"
require "pdf/reader"

RSpec.describe "Digital W-9 API endpoints", type: :request do
  include W9SpecHelpers
  include EmployeeLinkHelpers
  include OnboardingSlice2Helpers
  include ActiveSupport::Testing::TimeHelpers

  let(:company) { create(:company) }
  let(:admin) { create(:user, role: :org_admin, company: company, organization: company.organization, clerk_id: "clerk_w9_admin") }
  let(:accountant) { create(:user, role: :accountant, company: company, organization: company.organization, clerk_id: "clerk_w9_accountant") }
  let(:client_manager) { create(:user, :with_client_assignment, role: :client, client_access_level: "manager", company: company, organization: company.organization, clerk_id: "clerk_w9_mgr") }
  let(:client_viewer) { create(:user, :with_client_assignment, role: :client, client_access_level: "viewer", company: company, organization: company.organization, clerk_id: "clerk_w9_viewer") }
  let(:contractor) do
    create(:employee, company: company, employment_type: "contractor", contractor_type: "individual",
      first_name: "Casey", last_name: "Synthetic", email: "casey@example.test",
      ssn_encrypted: W9SpecHelpers::SYNTHETIC_SSN, w9_on_file: false)
  end

  before { stub_w9_fingerprint_key! }

  def auth_headers(user)
    bearer(user.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true).merge("X-Company-Id" => company.id.to_s)
  end

  def open_public_link(raw_token)
    post "/api/v1/public/w9_invites/exchange", params: { token: raw_token }, as: :json
    expect(response).to have_http_status(:ok)
    { "X-W9-Link-Session" => response.parsed_body.dig("data", "link_session") }
  end

  def enable_portal_tax_forms!
    TenantScope.with_company(company.id) do
      company.client_operating_profiles.create!(
        effective_on: PayrollBusinessClock.today, version: 1, offering: "payroll_service", hours_source: "manual",
        employee_portal_enabled: true,
        options: { "subdomain_enabled" => false, "employee_portal" => { "features" => { "tax_forms" => true } } }
      )
      activate_employee_app!(company)
    end
  end

  it "returns 404 module_switched_off when hr.w9_digital is off" do
    get "/api/v1/admin/w9_reviews", headers: auth_headers(admin)
    expect(response).to have_http_status(:not_found)
    expect(response.parsed_body["code"]).to eq("module_switched_off")
  end

  it "blocks real-company e-sign invites while ceremony is draft, and runs full invite-OTP-sign-review flow once approved" do
    TenantScope.with_company(company.id) { enable_w9_digital!(company, admin) }

    # Draft ceremony blocks real company invite with 503.
    post "/api/v1/admin/employees/#{contractor.id}/w9/invites",
      params: { recipient_email: contractor.email, email_binding_confirmed: true },
      headers: auth_headers(admin), as: :json
    expect(response).to have_http_status(:service_unavailable)
    expect(response.parsed_body["code"]).to eq("w9_ceremony_not_approved")

    # Approve ceremony + DRT confirmation.
    ceremony = create_approved_w9_ceremony!

    # Out-of-band email binding confirmation is required.
    post "/api/v1/admin/employees/#{contractor.id}/w9/invites",
      params: { recipient_email: contractor.email, email_binding_confirmed: false },
      headers: auth_headers(admin), as: :json
    expect(response).to have_http_status(:unprocessable_content)

    # Client viewer is forbidden from inviting.
    post "/api/v1/client/employees/#{contractor.id}/w9/invites",
      params: { recipient_email: contractor.email, email_binding_confirmed: true },
      headers: auth_headers(client_viewer), as: :json
    expect(response).to have_http_status(:forbidden)

    post "/api/v1/client/employees/#{contractor.id}/w9/invites",
      params: { recipient_email: "different@example.test", email_binding_confirmed: true },
      headers: auth_headers(client_manager), as: :json
    expect(response).to have_http_status(:unprocessable_content)

    # Client manager creates invite.
    raw_token = nil
    allow(W9Notifications::InviteEmail).to receive(:deliver_invite) do |token:, **|
      raw_token = token
      :captured
    end
    post "/api/v1/client/employees/#{contractor.id}/w9/invites",
      params: { recipient_email: contractor.email, email_binding_confirmed: true },
      headers: auth_headers(client_manager), as: :json
    expect(response).to have_http_status(:created)
    expect(raw_token).to be_present

    # Contractor opens invite link.
    link_headers = open_public_link(raw_token)
    expect(response.headers["Cache-Control"]).to include("no-store")

    # Send OTP and capture 6-digit code.
    otp_code = nil
    allow(W9Notifications::InviteEmail).to receive(:deliver_otp) do |code:, **|
      otp_code = code
      :captured
    end
    post "/api/v1/public/w9_invites/send_otp", headers: link_headers
    expect(response).to have_http_status(:ok)
    expect(otp_code).to match(/\A\d{6}\z/)

    # Wrong OTP fails with 422.
    post "/api/v1/public/w9_invites/verify_otp", headers: link_headers, params: { code: otp_code == "000000" ? "000001" : "000000" }, as: :json
    expect(response).to have_http_status(:unprocessable_content)

    # Valid OTP returns session token.
    post "/api/v1/public/w9_invites/verify_otp", headers: link_headers, params: { code: otp_code }, as: :json
    expect(response).to have_http_status(:ok)
    session_token = response.parsed_body.dig("data", "session_token")
    expect(session_token).to be_present
    expect(response.parsed_body.dig("data", "request", "company_name")).to eq(company.name)
    session_headers = { "X-W9-Session-Token" => session_token }

    # Foreign payee redirect returns 422 with W-8 / 8233 guidance.
    post "/api/v1/public/w9_invites/preview",
      params: { w9: synthetic_w9_entries("us_person_certified" => false) },
      headers: session_headers, as: :json
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["code"]).to eq("foreign_payee_w8_required")

    # Preview returns canonical masked payload and SHA-256 (no full TIN).
    entries = synthetic_w9_entries("line1_name" => "Casey Synthetic", "tin_type" => "itin", "tin" => W9SpecHelpers::SYNTHETIC_ITIN, "backup_withholding_item2_struck" => true)
    post "/api/v1/public/w9_invites/preview", params: { w9: entries }, headers: session_headers, as: :json
    expect(response).to have_http_status(:ok)
    expect(response.body).not_to include(W9SpecHelpers::SYNTHETIC_ITIN)
    preview_token = response.parsed_body.dig("data", "preview_token")
    payload_sha256 = response.parsed_body.dig("data", "payload_sha256")

    post "/api/v1/public/w9_invites/step", params: { step: "unrecognized" }, headers: session_headers, as: :json
    expect(response).to have_http_status(:unprocessable_content)
    %w[typed_name signer_title].each do |field|
      inputs = { w9: entries, payload_sha256: payload_sha256, preview_token: preview_token,
        typed_name: "Casey Synthetic", ceremony_version_id: ceremony.id }.merge(field.to_sym => "Casey 99-1234567")
      post "/api/v1/public/w9_invites/sign", params: inputs, headers: session_headers, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("details").keys).to eq([ field ])
    end

    # Tampered payload SHA-256 is rejected with 409.
    post "/api/v1/public/w9_invites/sign",
      params: { w9: entries, payload_sha256: "f" * 64, typed_name: "Casey Synthetic", ceremony_version_id: ceremony.id },
      headers: session_headers, as: :json
    expect(response).to have_http_status(:conflict)

    # Valid sign creates submission & pending review request, and consumes invite.
    post "/api/v1/public/w9_invites/sign",
      params: { w9: entries, payload_sha256: payload_sha256, preview_token: preview_token, typed_name: "Casey Synthetic", ceremony_version_id: ceremony.id },
      headers: session_headers, as: :json
    expect(response).to have_http_status(:created)
    expect(response.body).not_to include(W9SpecHelpers::SYNTHETIC_ITIN)

    # A used link gets the same answer as an unknown one.
    post "/api/v1/public/w9_invites/exchange", params: { token: raw_token }, as: :json
    expect(response).to have_http_status(:not_found)
    expect(response.parsed_body["code"]).to eq("link_unavailable")

    # Staff review queue lists it with backup withholding flag.
    get "/api/v1/admin/w9_reviews", headers: auth_headers(admin)
    expect(response).to have_http_status(:ok)
    review_id = response.parsed_body.dig("data", 0, "id")
    expect(response.parsed_body.dig("data", 0, "backup_withholding_item2_struck")).to be(true)

    # Accountant cannot apply or download agency copy.
    post "/api/v1/admin/w9_reviews/#{review_id}/apply", headers: auth_headers(accountant)
    expect(response).to have_http_status(:forbidden)
    post "/api/v1/admin/w9_reviews/#{review_id}/agency_copy", headers: auth_headers(accountant)
    expect(response).to have_http_status(:forbidden)

    # Without the TIN fingerprint key the review can't tell whether the ITIN
    # replaces the TIN on file: it says so, and Apply answers try-later (503)
    # rather than asking for a tick the review couldn't show.
    allow(Rails.application.credentials).to receive(:[]).with(:W9_TIN_FINGERPRINT_KEY_V1).and_return(nil)
    get "/api/v1/admin/w9_reviews/#{review_id}", headers: auth_headers(admin)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["data"]).to include("tin_replacement" => nil, "tin_replacement_unavailable" => true)
    post "/api/v1/admin/w9_reviews/#{review_id}/apply", headers: auth_headers(admin)
    expect(response).to have_http_status(:service_unavailable)
    expect(response.parsed_body["error"]).to match(/can't check the taxpayer ID right now.*Try again later/)
    stub_w9_fingerprint_key!

    # Admin applies and downloads agency copy containing full original ITIN.
    # The ITIN replaces the TIN on file, so Apply needs a tick and a reason.
    post "/api/v1/admin/w9_reviews/#{review_id}/apply", headers: auth_headers(admin)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["error"]).to match(/Tick the box and give a reason/)
    get "/api/v1/admin/w9_reviews/#{review_id}", headers: auth_headers(admin)
    on_file_version = response.parsed_body.dig("data", "tin_replacement", "on_file_version")
    expect(on_file_version).to be_present
    post "/api/v1/admin/w9_reviews/#{review_id}/apply",
      params: { tin_replacement: { confirmed: true, reason: "New ITIN issued", on_file_version: on_file_version } },
      headers: auth_headers(admin), as: :json
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("data", "status")).to eq("applied")

    post "/api/v1/admin/w9_reviews/#{review_id}/agency_copy", headers: auth_headers(admin)
    expect(response).to have_http_status(:ok)
    expect(response.headers["Cache-Control"]).to include("no-store")
    text = PDF::Reader.new(StringIO.new(response.body)).pages.first.text
    expect(text.gsub(/\s/, "")).to include("900703030")
  end

  it "locks out OTP after 5 failed verification attempts" do
    TenantScope.with_company(company.id) { enable_w9_digital!(company, admin) }
    create_approved_w9_ceremony!
    raw_token = nil
    allow(W9Notifications::InviteEmail).to receive(:deliver_invite) { |token:, **| raw_token = token; :captured }
    allow(SecureRandom).to receive(:random_number).with(1_000_000).and_return(246810)

    post "/api/v1/admin/employees/#{contractor.id}/w9/invites",
      params: { recipient_email: contractor.email, email_binding_confirmed: true },
      headers: auth_headers(admin), as: :json
    link_headers = open_public_link(raw_token)
    post "/api/v1/public/w9_invites/send_otp", headers: link_headers

    post "/api/v1/public/w9_invites/send_otp", headers: link_headers
    expect(response.parsed_body["code"]).to eq("otp_resend_cooldown")
    4.times do
      post "/api/v1/public/w9_invites/verify_otp", headers: link_headers, params: { code: "111111" }, as: :json
      expect(response).to have_http_status(:unprocessable_content)
    end
    travel (W9Digital::OTP_RESEND_COOLDOWN + 1.second) do
      post "/api/v1/public/w9_invites/send_otp", headers: link_headers
      expect(response).to have_http_status(:ok)
      post "/api/v1/public/w9_invites/verify_otp", headers: link_headers, params: { code: "111111" }, as: :json
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["code"]).to eq("link_unavailable")
    end
    travel W9Digital::OTP_LIFETIME + W9Digital::OTP_RESEND_COOLDOWN do
      post "/api/v1/public/w9_invites/send_otp", headers: link_headers
      expect(response.parsed_body["code"]).to eq("link_unavailable")
      post "/api/v1/public/w9_invites/exchange", params: { token: raw_token }, as: :json
      expect(response.parsed_body["code"]).to eq("link_unavailable")
    end
  end

  it "supports paper W-9 upload behind hr.w9_digital + hr.signed_form_uploads and staff invalidation" do
    TenantScope.with_company(company.id) do
      enable_w9_digital!(company, admin)
      enable_signed_form_uploads!(company, admin)
    end

    # Client viewer cannot upload paper W-9.
    post "/api/v1/client/employees/#{contractor.id}/w9/paper_upload",
      params: { file: synthetic_pdf_upload, received_on: Date.current.iso8601, legibility_confirmed: true },
      headers: auth_headers(client_viewer)
    expect(response).to have_http_status(:forbidden)

    post "/api/v1/client/employees/#{contractor.id}/signed_form_uploads",
      params: { form_kind: "w9", file: synthetic_pdf_upload, received_on: Date.current.iso8601, legibility_confirmed: true },
      headers: auth_headers(client_manager)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["paper_upload_path"]).to end_with("/employees/#{contractor.id}/w9/paper_upload")
    expect(TenantScope.with_company(company.id) { EmployeeSignedFormUpload.where(employee_id: contractor.id).count }).to eq(0)

    # Client manager uploads paper W-9 without counsel approval.
    filename = "W9 Jordan #{W9SpecHelpers::SYNTHETIC_SSN}.pdf"
    post "/api/v1/client/employees/#{contractor.id}/w9/paper_upload",
      params: { file: synthetic_pdf_upload(filename: filename), received_on: Date.current.iso8601, legibility_confirmed: true },
      headers: auth_headers(client_manager)
    expect(response).to have_http_status(:created)
    upload_id = response.parsed_body.dig("data", "upload_id")
    review_id = response.parsed_body.dig("data", "review_request_id")
    expect(response.parsed_body.dig("data", "submission", "original_filename")).to eq("signed-w9.pdf")
    TenantScope.with_company(company.id) do
      expect(EmployeeSignedFormUpload.find(upload_id).original_filename).to eq("signed-w9.pdf")
      expect(EmployeeW9ReviewRequest.find(review_id).submission.payload["original_filename"]).to eq("signed-w9.pdf")
    end

    # Client viewer sees metadata but gets 403 on raw download.
    get "/api/v1/client/employees/#{contractor.id}/signed_form_uploads/#{upload_id}/download",
      headers: auth_headers(client_viewer)
    expect(response).to have_http_status(:forbidden)

    post "/api/v1/admin/w9_reviews/#{review_id}/invalid",
      params: { reason: "incomplete_or_illegible", note: "Signature line is cut off" },
      headers: auth_headers(admin), as: :json
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("data", "status")).to eq("rejected")
  end

  [ W9SpecHelpers::SYNTHETIC_EIN, W9SpecHelpers::SYNTHETIC_SSN.tr("-", ".") ].each do |tin|
    it "rejects a #{tin.include?('.') ? 'dotted SSN' : 'formatted EIN'} in paper W-9 upload notes" do
      TenantScope.with_company(company.id) do
        enable_w9_digital!(company, admin)
        enable_signed_form_uploads!(company, admin)
      end

      post "/api/v1/client/employees/#{contractor.id}/w9/paper_upload",
        params: { file: synthetic_pdf_upload, received_on: Date.current.iso8601, legibility_confirmed: true, notes: "Contains #{tin}" },
        headers: auth_headers(client_manager)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.body).not_to include(tin)
      expect(TenantScope.with_company(company.id) { EmployeeSignedFormUpload.where(employee_id: contractor.id).count }).to eq(0)
    end

    it "rejects a #{tin.include?('.') ? 'dotted SSN' : 'formatted EIN'} in W-9 invalidation notes" do
      review = TenantScope.with_company(company.id) do
        enable_w9_digital!(company, admin)
        enable_signed_form_uploads!(company, admin)
        W9PaperUploadService.new(company: company, employee: contractor, actor: admin, file: synthetic_pdf_upload,
          received_on: Date.current, legibility_confirmed: true).call!.review_request
      end

      post "/api/v1/admin/w9_reviews/#{review.id}/invalid",
        params: { reason: "other", note: "Contains #{tin}" }, headers: auth_headers(admin), as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.body).not_to include(tin)
      expect(TenantScope.with_company(company.id) { review.reload.status }).to eq("pending")
    end
  end

  it "distinguishes switch-off from missing access and binds portal signing to the session" do
    enable_portal_tax_forms!
    ceremony = create_approved_w9_ceremony!
    portal_user = create(:user, role: :portal_employee, company: company, organization: company.organization, clerk_id: "clerk_w9_contractor")
    link = EmployeeAccountLink.create!(company: company, employee: contractor, user: portal_user, status: "active")

    portal_headers = bearer(portal_user.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true).merge("X-Employee-Link-Id" => link.id.to_s)
    entries = synthetic_w9_entries("tin_type" => "ssn", "tin" => W9SpecHelpers::SYNTHETIC_SSN)

    get "/api/v1/employee/w9", headers: portal_headers.except("X-Employee-Link-Id")
    expect(response).to have_http_status(:not_found)
    expect(response.body).to be_empty
    get "/api/v1/employee/w9", headers: portal_headers
    expect(response).to have_http_status(:not_found)
    expect(response.parsed_body).to eq("code" => "module_switched_off")
    TenantScope.with_company(company.id) { enable_w9_digital!(company, admin) }

    post "/api/v1/employee/w9/preview", params: { w9: entries }, headers: portal_headers, as: :json
    expect(response).to have_http_status(:ok)
    preview_token = response.parsed_body.dig("data", "preview_token")
    sha = response.parsed_body.dig("data", "payload_sha256")

    sign_params = { w9: entries, payload_sha256: sha, preview_token: preview_token, typed_name: "Casey Synthetic", ceremony_version_id: ceremony.id }
    other_session = bearer(portal_user.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true, sid: "sess_w9_other")
      .merge("X-Employee-Link-Id" => link.id.to_s)
    post "/api/v1/employee/w9/sign", params: sign_params, headers: other_session, as: :json
    expect(response).to have_http_status(:conflict)

    effects = []
    collect_locks = lambda do |*, payload|
      match = payload[:sql].match(/FROM "([^"]+)" .* FOR UPDATE/)
      effects << match[1] if match && %w[companies employees users employee_account_links].include?(match[1])
    end
    allow_any_instance_of(R2StorageService).to receive(:upload_immutable_private) { effects << "upload" }
    ActiveSupport::Notifications.subscribed(collect_locks, "sql.active_record") do
      post "/api/v1/employee/w9/sign", params: sign_params, headers: portal_headers, as: :json
    end
    expect(effects).to start_with("upload", "companies", "employees", "users", "employee_account_links")
    expect(response).to have_http_status(:created)
    post "/api/v1/employee/w9/sign", params: sign_params, headers: portal_headers, as: :json
    expect(response).to have_http_status(:conflict)
    expect(response.body).not_to include(W9SpecHelpers::SYNTHETIC_SSN)
  end

  it "refuses an app preview that cancelling the request or a quarantine couldn't clear" do
    enable_portal_tax_forms!
    ceremony = create_approved_w9_ceremony!
    portal_user = create(:user, role: :portal_employee, company: company, organization: company.organization, clerk_id: "clerk_w9_cancel")
    link = EmployeeAccountLink.create!(company: company, employee: contractor, user: portal_user, status: "active")
    headers = bearer(portal_user.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true).merge("X-Employee-Link-Id" => link.id.to_s)
    entries = synthetic_w9_entries
    preview = lambda do
      post "/api/v1/employee/w9/preview", params: { w9: entries }, headers: headers, as: :json
      expect(response).to have_http_status(:ok)
      response.parsed_body.fetch("data").slice("preview_token", "payload_sha256")
        .merge(w9: entries, typed_name: "Casey Synthetic", ceremony_version_id: ceremony.id)
    end
    sign = ->(reviewed) { post "/api/v1/employee/w9/sign", params: reviewed, headers: headers, as: :json }
    # What W9Routes leaves behind when another transaction holds the app link.
    skipping_the_app_link = lambda do |change|
      saved = link.reload.w9_signing_preview
      expect(saved).to be_present
      change.call
      link.update_columns(w9_signing_preview: saved)
    end
    submissions = -> { TenantScope.with_company(company.id) { EmployeeW9Submission.where(employee: contractor).count } }
    TenantScope.with_company(company.id) { enable_w9_digital!(company, admin) }
    slice2_form_requests_on!(company, admin)
    TenantScope.with_company(company.id) do
      W9InviteService.create!(company: company, employee: contractor, actor: admin,
        recipient_email: contractor.email, email_binding_confirmed: true)
    end

    reviewed = preview.call
    TenantScope.with_company(company.id) do
      request = OnboardingFormRequest.open_requests.sole
      skipping_the_app_link.call(-> { OnboardingFormRequests.cancel!(request: request, actor: admin) })
      expect(request.reload.status).to eq("cancelled")
    end
    sign.call(reviewed)
    expect(response).to have_http_status(:conflict)
    expect(submissions.call).to eq(0)

    # Reviewing the form again works.
    sign.call(preview.call)
    expect(response).to have_http_status(:created)

    reviewed = preview.call
    TenantScope.with_company(company.id) do
      review = EmployeeW9ReviewRequest.find_by!(employee: contractor, status: "pending")
      skipping_the_app_link.call(-> { W9Quarantine.quarantine!(review: review, actor: admin) })
    end
    sign.call(reviewed)
    expect(response).to have_http_status(:conflict)
    expect(submissions.call).to eq(1)
  end

  it "closes the emailed link when the app signs, and ends an app preview when paper arrives" do
    enable_portal_tax_forms!
    ceremony = create_approved_w9_ceremony!
    portal_user = create(:user, role: :portal_employee, company: company, organization: company.organization, clerk_id: "clerk_w9_routes")
    link = EmployeeAccountLink.create!(company: company, employee: contractor, user: portal_user, status: "active")
    headers = bearer(portal_user.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true).merge("X-Employee-Link-Id" => link.id.to_s)
    entries = synthetic_w9_entries
    preview = lambda do
      post "/api/v1/employee/w9/preview", params: { w9: entries }, headers: headers, as: :json
      response.parsed_body.fetch("data").slice("preview_token", "payload_sha256")
        .merge(w9: entries, typed_name: "Casey Synthetic", ceremony_version_id: ceremony.id)
    end
    invite = TenantScope.with_company(company.id) do
      enable_w9_digital!(company, admin)
      enable_signed_form_uploads!(company, admin)
      W9InviteService.create!(company: company, employee: contractor, actor: admin,
        recipient_email: contractor.email, email_binding_confirmed: true).invite
    end

    post "/api/v1/employee/w9/sign", params: preview.call, headers: headers, as: :json
    expect(response).to have_http_status(:created)
    expect(TenantScope.with_company(company.id) { invite.reload }).to have_attributes(status: "revoked", revoke_reason: "signed_elsewhere")

    # Even a preview the close had to skip can't sign over the newer paper.
    reviewed = preview.call
    TenantScope.with_company(company.id) do
      saved = link.reload.w9_signing_preview
      W9PaperUploadService.new(company: company, employee: contractor, actor: admin, file: synthetic_pdf_upload,
        received_on: Date.current, legibility_confirmed: true).call!
      expect(link.reload.w9_signing_preview).to be_nil
      link.update_columns(w9_signing_preview: saved)
    end
    post "/api/v1/employee/w9/sign", params: reviewed, headers: headers, as: :json
    expect(response).to have_http_status(:conflict)

    # The same for a preview skipped while a new link was sent.
    reviewed = preview.call
    TenantScope.with_company(company.id) do
      saved = link.reload.w9_signing_preview
      W9InviteService.create!(company: company, employee: contractor, actor: admin,
        recipient_email: contractor.email, email_binding_confirmed: true)
      link.update_columns(w9_signing_preview: saved)
    end
    post "/api/v1/employee/w9/sign", params: reviewed, headers: headers, as: :json
    expect(response).to have_http_status(:conflict)
    post "/api/v1/employee/w9/sign", params: preview.call, headers: headers, as: :json
    expect(response).to have_http_status(:created)
  end

  it "does not keep a portal signature when the account is deactivated during its upload" do
    enable_portal_tax_forms!
    TenantScope.with_company(company.id) { enable_w9_digital!(company, admin) }
    ceremony = create_approved_w9_ceremony!
    portal_user = create(:user, role: :portal_employee, company: company, organization: company.organization, clerk_id: "clerk_w9_deactivated")
    link = EmployeeAccountLink.create!(company: company, employee: contractor, user: portal_user, status: "active")
    headers = bearer(portal_user.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true).merge("X-Employee-Link-Id" => link.id.to_s)
    entries = synthetic_w9_entries

    post "/api/v1/employee/w9/preview", params: { w9: entries }, headers: headers, as: :json
    expect(response).to have_http_status(:ok)
    params = response.parsed_body.fetch("data").slice("preview_token", "payload_sha256")
      .merge(w9: entries, typed_name: "Casey Synthetic", ceremony_version_id: ceremony.id)
    allow_any_instance_of(R2StorageService).to receive(:upload_immutable_private) { portal_user.update!(active: false) }

    post "/api/v1/employee/w9/sign", params: params, headers: headers, as: :json
    expect(response).to have_http_status(:not_found)
    expect(TenantScope.with_company(company.id) { EmployeeW9Submission.where(employee_id: contractor.id) }).to be_empty
  end

  it "allows the demo company to use draft W-9 ceremony wording" do
    demo = create(:company, demo: true)
    demo_admin = create(:user, role: :org_admin, company: demo, organization: demo.organization, clerk_id: "clerk_w9_demo_admin")
    demo_contractor = create(:employee, company: demo, employment_type: "contractor", contractor_type: "individual",
      email: "demo-contractor@example.test", ssn_encrypted: W9SpecHelpers::DEMO_SYNTHETIC_SSN, w9_on_file: false)
    TenantScope.with_company(demo.id) { enable_w9_digital!(demo, demo_admin) }

    demo_headers = bearer(demo_admin.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true).merge("X-Company-Id" => demo.id.to_s)
    sent_tokens = []
    allow(W9Notifications::InviteEmail).to receive(:deliver_invite).and_wrap_original do |original, invite:, token:|
      sent_tokens << token
      original.call(invite: invite, token: token)
    end
    post "/api/v1/admin/employees/#{demo_contractor.id}/w9/invites",
      params: { recipient_email: demo_contractor.email, email_binding_confirmed: true },
      headers: demo_headers, as: :json
    expect(response).to have_http_status(:created)
    # The one-time link goes only to the email, never back to the staff screen.
    expect(response.parsed_body["data"]).to include("demo" => true)
    expect(response.parsed_body["data"]).not_to have_key("invite_url")
    expect(sent_tokens.size).to eq(1)
    expect(response.body).not_to include(sent_tokens.first)
    expect(response.body).not_to include("/w9#t=")
  end

  it "says nothing about a demo, and returns no link or token, for a real company's invite" do
    TenantScope.with_company(company.id) { enable_w9_digital!(company, admin) }
    create_approved_w9_ceremony!
    sent_tokens = []
    allow(W9Notifications::InviteEmail).to receive(:deliver_invite).and_wrap_original do |original, invite:, token:|
      sent_tokens << token
      original.call(invite: invite, token: token)
    end
    post "/api/v1/admin/employees/#{contractor.id}/w9/invites",
      params: { recipient_email: contractor.email, email_binding_confirmed: true },
      headers: auth_headers(admin), as: :json
    expect(response).to have_http_status(:created), response.body
    expect(response.parsed_body["data"].keys).not_to include("demo", "invite_url")
    expect(response.body).not_to include(sent_tokens.first)
  end
end
