# frozen_string_literal: true

require "rails_helper"

# The login-free W-4 link (docs/design/LOGIN_FREE_W4_LINK_2026-12-22.md):
# token -> link session -> emailed code -> signing session -> the W-4 pages.
RSpec.describe "Public W-4 link", type: :request do
  include ActiveSupport::Testing::TimeHelpers
  include EmployeeLinkHelpers
  include W4ReviewSpecHelpers

  let(:company) { create(:company, name: "Synthetic Requester", subdomain_slug: "w4-link") }
  let(:admin) { create(:user, role: :org_admin, organization: company.organization, company: company, clerk_id: "user_w4_link_admin") }
  let(:employee) do
    create(:employee, company: company, first_name: "Rowan", middle_name: "Quinn", last_name: "Synthetic",
      email: "rowan@example.test", address_line1: "1 Stored Rd", city: "Tamuning", state: "GU", zip: "96913",
      ssn_encrypted: "900-43-1010", hire_date: Date.new(2026, 5, 1))
  end
  let(:identity) do
    { first_name: "Rowan", middle_initial: "Q", last_name: "Synthetic", address_line1: "101 Sample St", city: "Agana",
      state: "GU", zip: "96910", nonresident_alien: false }
  end
  let(:answers) do
    {
      "filing" => { filing_status: "married" },
      "jobs" => { w4_step2_multiple_jobs: true },
      "credits" => { step3_children_credit: "2200.00", w4_dependent_credit: "2210.25" },
      "adjustments" => { additional_withholding: "9.53" },
      "exempt" => { withholding_exempt: false }
    }
  end
  let(:codes) { [] }
  let(:storage) { instance_double(R2StorageService) }
  let(:objects) { {} }
  let!(:ceremony) do
    W4CeremonyVersion.create!(company: company, version: "synthetic-approved", text: W4EmployeeSigning::DRAFT_TEXT,
      status: "approved", approved_at: 1.day.ago, approval_reference: "Synthetic test approval")
  end

  around { |example| travel_to(Time.utc(2026, 6, 20, 17, 45)) { example.run } }

  before do
    stub_w4_fingerprint_key!
    allow(Rails.application.credentials).to receive(:[]).with(:W4_LINK_OTP_HMAC_KEY).and_return("synthetic-w4-link-otp-key")
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with(W4GoLiveGates::DRT_REFERENCE_ENV).and_return("synthetic DRT answer")
    allow(R2StorageService).to receive(:new).and_return(storage)
    allow(storage).to receive(:upload_immutable_private) { |key, bytes, **| objects[key] = bytes; key }
    allow(storage).to receive(:download_with_limit) { |key, **| objects[key] }
    allow(storage).to receive(:delete) { |key| objects.delete(key) }
    allow(W4LinkEmail).to receive(:deliver_otp) { |code:, **| codes << code; :captured }
    enable_w4_review!(company, admin)
  end

  def in_company(&) = TenantScope.with_company(company.id, &)

  def issue!(worker = employee)
    in_company do
      Employee.transaction do
        EmployeeLinks.lock_company!(company.id)
        locked = Employee.lock("FOR NO KEY UPDATE").find(worker.id)
        W4LinkService.issue!(employee: locked, actor: admin)
      end
    end
  end

  def public_post(action, headers: {}, **params)
    post "/api/v1/public/w4_invites/#{action}", params: params, headers: headers, as: :json
    response
  end

  def open_link(value)
    public_post(:exchange, token: value)
    { "X-W4-Link-Session" => response.parsed_body.dig("data", "link_session").to_s }
  end

  def verify(link)
    public_post(:send_otp, headers: link)
    public_post(:verify_otp, headers: link, code: codes.last)
    { "X-W4-Session-Token" => response.parsed_body.dig("data", "session_token").to_s }
  end

  def expect_unavailable
    expect(response).to have_http_status(:not_found)
    expect(response.parsed_body).to eq("error" => W4LinkService::LINK_UNAVAILABLE, "code" => "link_unavailable")
  end

  def save_step(session, step, values = {}, ssn: nil, draft_id: nil, payload_sha256: nil)
    public_post(:save_step, headers: session, year: 2026, step: step, w4_entries: values, ssn: ssn, draft_id: draft_id,
      payload_sha256: payload_sha256)
  end

  # The employee app's own sequence (employee_w4_signing_spec.rb), on the link.
  def fill_in(session)
    save_step(session, "identity", identity, ssn: "900-43-1010")
    expect(response).to have_http_status(:ok), response.body
    id = response.parsed_body.dig("data", "id")
    answers.each do |step, fields|
      save_step(session, step, fields, draft_id: id)
      expect(response).to have_http_status(:ok), response.body
    end
    save_step(session, "review", draft_id: id, payload_sha256: response.parsed_body.dig("data", "preview", "payload_sha256"))
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body.fetch("data")
  end

  def sign(session, form, typed_name: "Rowan Q. Synthetic")
    public_post(:confirm, headers: session, draft_id: form.fetch("id"), payload_sha256: form.dig("review", "payload_sha256"))
    expect(response).to have_http_status(:ok), response.body
    confirmed = response.parsed_body.fetch("data")
    public_post(:sign, headers: session, draft_id: form.fetch("id"), w4_entries: confirmed.dig("review", "entries"),
      payload_sha256: confirmed.dig("review", "payload_sha256"), ceremony_version_id: confirmed.dig("ceremony", "id"),
      ceremony_digest: confirmed.dig("ceremony", "digest"), typed_name: typed_name)
  end

  it "verifies the emailed code, fills in and signs a W-4 with no app login, and closes the link" do
    invite, token = issue!
    link = open_link(token)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["data"].keys).to contain_exactly("state", "link_session")
    expect(response.headers["Cache-Control"]).to include("no-store")
    expect(response.body).not_to match(/Synthetic Requester|rowan/i)
    expect(codes).to be_empty

    session = verify(link)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("data", "request", "company_name")).to eq("Synthetic Requester")
    expect(response.body).not_to include("1 Stored Rd")

    public_post(:draft, headers: session)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("data", "suggested_entries").keys).to contain_exactly("first_name", "middle_initial", "last_name")
    expect(response.body).not_to include("1 Stored Rd")

    form = fill_in(session)
    sign(session, form)
    expect(response).to have_http_status(:created), response.body
    expect(response.parsed_body.dig("data", "received_on")).to eq("2026-06-21")
    expect(response.body).not_to match(/900-43|1010/)

    signature = in_company { EmployeeW4Signature.find_by!(employee_w4_invite_id: invite.id) }
    expect(signature).to have_attributes(auth_level: "email_code", user_id: nil, employee_account_link_id: nil,
      signing_mode: "self_service", ssn_matched_record: true, typed_name: "Rowan Q. Synthetic")
    expect(signature.second_factor_verified_at).to be <= signature.signed_at
    request = in_company { EmployeeChangeRequest.find_by!(employee_w4_signature_id: signature.id) }
    expect(request).to be_pending
    expect(request.requested_by_id).to eq(admin.id)
    expect(in_company { invite.reload }).to have_attributes(status: "completed", otp_session_digest: nil)
    expect(in_company { EmployeeW4Draft.where(employee_w4_invite_id: invite.id) }).to be_empty
    expect(AuditLog.where(action: "employee_w4#link_created").pluck(:metadata).to_s).not_to include(token)

    # Single use: neither the link nor its session works again.
    open_link(token)
    expect_unavailable
    public_post(:draft, headers: session)
    expect_unavailable
  end

  it "gives every unusable credential the same answer and keeps each credential to its own step" do
    _invite, token = issue!
    public_post(:exchange, token: "x" * 43)
    expect_unavailable
    post "/api/v1/public/w4_invites/exchange?token=#{token}", as: :json
    expect_unavailable

    link = open_link(token)
    %i[draft save_step confirm sign].each do |action|
      public_post(action, headers: { "X-W4-Session-Token" => link.fetch("X-W4-Link-Session") })
      expect_unavailable
    end
    session = verify(link)
    public_post(:send_otp, headers: { "X-W4-Link-Session" => session.fetch("X-W4-Session-Token") })
    expect_unavailable
  end

  it "locks out after five wrong codes with the same answer as a dead link" do
    _invite, token = issue!
    link = open_link(token)
    public_post(:send_otp, headers: link)
    wrong = codes.last == "000000" ? "000001" : "000000"
    4.times do
      public_post(:verify_otp, headers: link, code: wrong)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["code"]).to eq("otp_invalid")
    end
    public_post(:verify_otp, headers: link, code: wrong)
    expect_unavailable
    public_post(:verify_otp, headers: link, code: codes.last)
    expect_unavailable
  end

  it "waits a minute between codes" do
    _invite, token = issue!
    link = open_link(token)
    public_post(:send_otp, headers: link)
    public_post(:send_otp, headers: link)
    expect(response).to have_http_status(:too_many_requests)
    expect(response.parsed_body["code"]).to eq("otp_resend_cooldown")
    travel 61.seconds
    public_post(:send_otp, headers: link)
    expect(response).to have_http_status(:ok)
    expect(codes.size).to eq(2)
  end

  it "says when the code email didn't go out, and lets the worker ask again right away within the send limit" do
    invite, token = issue!
    link = open_link(token)
    allow(W4LinkEmail).to receive(:deliver_otp).and_return(:failed)
    public_post(:send_otp, headers: link)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["code"]).to eq("otp_delivery_failed")
    expect(in_company { invite.reload }).to have_attributes(otp_digest: nil, otp_sent_at: nil)

    allow(W4LinkEmail).to receive(:deliver_otp) { |code:, **| codes << code; :captured }
    public_post(:send_otp, headers: link)
    expect(response).to have_http_status(:ok)
    public_post(:verify_otp, headers: link, code: codes.last)
    expect(response).to have_http_status(:ok)

    # Failed sends still count toward the 15-minute limit (5 in 15 minutes).
    travel W4LinkRules::OTP_RESEND_COOLDOWN + 1.second
    link = open_link(token) # verifying used up the link session, as on the page
    allow(W4LinkEmail).to receive(:deliver_otp).and_return(:failed)
    (W4LinkRules::OTP_SENDS_PER_WINDOW - 2).times do
      public_post(:send_otp, headers: link)
      expect(response.parsed_body["code"]).to eq("otp_delivery_failed")
    end
    public_post(:send_otp, headers: link)
    expect(response).to have_http_status(:too_many_requests)
  end

  it "expires after 14 days" do
    invite, token = issue!
    travel W4LinkRules::INVITE_LIFETIME + 1.minute
    open_link(token)
    expect_unavailable
    expect(in_company { invite.reload.expired? }).to be(true)
  end

  it "asks for a new code when the signing session lapses, and keeps the draft" do
    _invite, token = issue!
    session = verify(open_link(token))
    save_step(session, "identity", identity, ssn: "900-43-1010")
    expect(response).to have_http_status(:ok)
    travel W4LinkRules::SESSION_LIFETIME + 1.minute
    public_post(:draft, headers: session)
    expect(response).to have_http_status(:unauthorized)
    expect(response.parsed_body["code"]).to eq("otp_verification_required")

    again = verify(open_link(token))
    public_post(:draft, headers: again)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("data", "draft", "steps")).to eq([ "identity" ])
  end

  it "refuses a wrong Social Security number and shows only the name before it matches" do
    _invite, token = issue!
    session = verify(open_link(token))
    save_step(session, "identity", identity, ssn: "900-43-1099")
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["code"]).to eq("w4_ssn_mismatch")
  end

  it "stops a link that reached the wrong person" do
    invite, token = issue!
    link = open_link(token)
    public_post(:not_meant_for_me, headers: link)
    expect(response.parsed_body).to eq("data" => { "state" => "stopped" })
    expect(in_company { invite.reload }).to have_attributes(status: "revoked", revoke_reason: "recipient_reported")
    open_link(token)
    expect_unavailable
  end

  it "closes the link when the worker's email changes" do
    invite, token = issue!
    session = verify(open_link(token))
    patch "/api/v1/admin/employees/#{employee.id}", params: { employee: { email: "rowan.new@example.test" } }, as: :json,
      headers: bearer(admin.clerk_id).merge("X-Company-Id" => company.id.to_s)
    expect(response).to have_http_status(:ok), response.body
    expect(in_company { invite.reload }).to have_attributes(status: "revoked", revoke_reason: "email_changed", otp_session_digest: nil)
    public_post(:draft, headers: session)
    expect_unavailable
    open_link(token)
    expect_unavailable
  end

  it "closes the link when a newer link replaces it, and when the worker is terminated" do
    first, token = issue!
    second, second_token = issue!
    expect(in_company { first.reload }).to have_attributes(status: "revoked", revoke_reason: "reissued")
    open_link(token)
    expect_unavailable
    open_link(second_token)
    expect(response).to have_http_status(:ok)

    in_company { employee.update_columns(status: "terminated", termination_date: Date.new(2026, 6, 19)) }
    open_link(second_token)
    expect_unavailable
    expect(in_company { second.reload }).to have_attributes(status: "revoked", revoke_reason: "terminated")
  end

  def paper_params(**overrides)
    { w4_paper_entry: { received_on: "2026-06-19", w4_signed_on: "2026-06-19", w4_form_version: 2026, filing_status: "married",
      w4_original_holder: "cornerstone_file", w4_original_location: "Cabinet A", w4_effective_on: "2026-06-19",
      w4_change_reason: "Paper form received" }.merge(overrides) }
  end

  it "closes the link when staff enter a paper W-4" do
    invite, token = issue!
    session = verify(open_link(token))
    post "/api/v1/admin/employees/#{employee.id}/w4_paper_entry", params: paper_params, as: :json,
      headers: bearer(admin.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true).merge("X-Company-Id" => company.id.to_s)
    expect(response).to have_http_status(:created), response.body
    expect(in_company { invite.reload }).to have_attributes(status: "revoked", revoke_reason: "paper_received", otp_session_digest: nil)
    public_post(:draft, headers: session)
    expect_unavailable
  end

  it "closes the link when a client manager enters a paper W-4" do
    invite, token = issue!
    manager = create(:user, :with_client_assignment, role: "client", client_access_level: "manager",
      clerk_id: "user_w4_link_manager", company: company, organization: company.organization)
    post "/api/v1/client/employees/#{employee.id}/w4_paper_entry", as: :json,
      params: { w4_paper_entry: paper_w4(received_on: "2026-06-19") },
      headers: bearer(manager.clerk_id, fva: [ 0, 1 ], two_factor_enabled: true).merge("X-Company-Id" => company.id.to_s)
    expect(response).to have_http_status(:created), response.body
    expect(in_company { invite.reload }).to have_attributes(status: "revoked", revoke_reason: "paper_received")
    open_link(token)
    expect_unavailable
  end

  it "tells the people who can fix the address when a link reached the wrong person" do
    _invite, token = issue!
    link = open_link(token)
    expect { public_post(:not_meant_for_me, headers: link) }
      .to change(PortalNotificationEvent.where(event_type: "w4_link_reported"), :count).by(2)
    event = PortalNotificationEvent.where(event_type: "w4_link_reported").first
    email = PortalNotifications::Email.new(audience: "staff", delivery_mode: "immediate", events: [ event ])
    expect(email.html).to include("/companies/#{company.id}/employees/#{employee.id}\"", "wasn&#39;t meant for them")
    expect(email.html).not_to include(token)
  end

  it "alerts the manager who sent the link, and records the worker as the one who submitted it" do
    # The sender is on the company's notice list: the worker signed, so the
    # sender is not the event's actor and gets the alert.
    PortalNotificationRecipient.create!(company: company, user: admin)
    invite, token = issue!
    session = verify(open_link(token))
    sign(session, fill_in(session))
    expect(response).to have_http_status(:created), response.body
    request = in_company { EmployeeChangeRequest.find_by!(employee_w4_signature_id: EmployeeW4Signature.find_by!(employee_w4_invite_id: invite.id).id) }
    expect(request.requested_by_id).to eq(admin.id)
    submitted = AuditLog.where(action: "employee_w4#submitted", record_id: request.id).sole
    expect(submitted).to have_attributes(user_id: nil, actor_type: "employee")
    events = PortalNotificationEvent.where(event_type: "w4_submitted", subject_id: request.id)
    expect(events).to be_present
    expect(events.pluck(:actor_id)).to all(be_nil)
    recipients = events.flat_map { |event| PortalNotifications::Recipients.resolve(event).first.map { |target| target.user&.id } }
    expect(recipients).to include(admin.id)
  end

  it "keeps a staff member who is also this W-2 worker, with no app link, from deciding their own W-4" do
    namesake = create(:user, role: :org_admin, organization: company.organization, company: company,
      name: "Rowan Synthetic", email: "rowan@example.test", clerk_id: "user_w4_link_namesake")
    invite, token = issue!
    session = verify(open_link(token))
    sign(session, fill_in(session))
    expect(response).to have_http_status(:created), response.body
    request = in_company { EmployeeChangeRequest.find_by!(employee_w4_signature_id: EmployeeW4Signature.find_by!(employee_w4_invite_id: invite.id).id) }
    expect(in_company { request.same_person_reviewer?(namesake) }).to be(true)
    expect(in_company { request.same_person_reviewer?(admin) }).to be(false)
  end

  it "closes a link whose worker changed before signing, and the close stays after the refusal" do
    invite, token = issue!
    session = verify(open_link(token))
    form = fill_in(session)
    in_company { employee.update_columns(status: "terminated", termination_date: Date.new(2026, 6, 19)) }
    public_post(:confirm, headers: session, draft_id: form.fetch("id"), payload_sha256: form.dig("review", "payload_sha256"))
    expect(response).to have_http_status(:not_found)
    expect(in_company { invite.reload }).to have_attributes(status: "revoked", revoke_reason: "terminated")
  end

  it "is unavailable while Digital W-4 is off" do
    _invite, token = issue!
    in_company do
      open_switch = CompanyModuleSwitch.open.find_by!(company_id: company.id, key: "hr.w4_digital")
      ModuleSwitch.turn_off!(company, "hr.w4_digital", actor: admin, expected_id: open_switch.id, reason: "Synthetic pause")
    end
    open_link(token)
    expect_unavailable
  end

  context "next to an employee who signs in the app" do
    let(:worker) { create(:user, role: :portal_employee, organization: company.organization, company: company, clerk_id: "user_w4_link_twin") }
    let(:twin) do
      create(:employee, company: company, first_name: "Avery", middle_name: "Quinn", last_name: "Synthetic",
        email: "avery@example.test", ssn_encrypted: "900-43-1011", hire_date: Date.new(2026, 5, 1))
    end
    let(:twin_link) { EmployeeAccountLink.create!(company: company, employee: twin, user: worker, status: "active") }
    let(:origin) { "https://w4-link.shimizu-technology.com" }

    before do
      company.client_operating_profiles.create!(
        effective_on: PayrollBusinessClock.today, version: 1, offering: "payroll_service", hours_source: "manual",
        employee_portal_enabled: true,
        options: { "subdomain_enabled" => true, "employee_portal" => { "features" => { "tax_forms" => true, "w4_requests" => true } } }
      )
      activate_employee_app!(company)
      allow(MfaPolicy).to receive(:enabled?).and_return(true)
    end

    def app_headers
      bearer(worker.clerk_id, azp: origin, fva: [ 0, 1 ], two_factor_enabled: true)
        .merge("Origin" => origin, "X-Employee-Link-Id" => twin_link.id.to_s)
    end

    def app_sign!
      patch_step = lambda do |step, values = {}, **extra|
        patch "/api/v1/employee/w4/draft", params: { year: 2026, step: step, w4_entries: values, **extra }, headers: app_headers, as: :json
        expect(response).to have_http_status(:ok), response.body
        response.parsed_body
      end
      form = patch_step.call("identity", identity.merge(first_name: "Avery"), ssn: "900-43-1011")
      answers.each { |step, fields| form = patch_step.call(step, fields, draft_id: form.fetch("id")) }
      form = patch_step.call("review", draft_id: form.fetch("id"), payload_sha256: form.dig("preview", "payload_sha256"))
      post "/api/v1/employee/w4/confirm", params: { draft_id: form.fetch("id"), payload_sha256: form.dig("review", "payload_sha256") },
        headers: app_headers, as: :json
      expect(response).to have_http_status(:ok), response.body
      confirmed = response.parsed_body
      post "/api/v1/employee/w4/sign", params: {
        draft_id: form.fetch("id"), payload_sha256: confirmed.dig("review", "payload_sha256"), w4_entries: confirmed.dig("review", "entries"),
        ceremony_version_id: confirmed.dig("ceremony", "id"), ceremony_digest: confirmed.dig("ceremony", "digest"), typed_name: "Avery Q. Synthetic"
      }, headers: app_headers, as: :json
      expect(response).to have_http_status(:created), response.body
      in_company { EmployeeW4Signature.where(employee_id: twin.id).sole }
    end

    def apply!(signature)
      request = in_company { EmployeeChangeRequest.find_by!(employee_w4_signature_id: signature.id) }
      staff = bearer(admin.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true).merge("X-Company-Id" => company.id.to_s)
      get "/api/v1/admin/w4_reviews/#{request.id}", headers: staff
      expect(response).to have_http_status(:ok), response.body
      post "/api/v1/admin/w4_reviews/#{request.id}/apply",
        params: { effective_on: response.parsed_body.dig("data", "timing", "default_effective_on") }, headers: staff
      expect(response).to have_http_status(:ok), response.body
      in_company { EmployeeW4Election.find_by!(employee_change_request_id: request.id) }
    end

    it "signs the same W-4 the app does, and staff apply it the same way" do
      app_signature = app_sign!
      invite, token = issue!
      session = verify(open_link(token))
      sign(session, fill_in(session))
      expect(response).to have_http_status(:created), response.body
      link_signature = in_company { EmployeeW4Signature.find_by!(employee_w4_invite_id: invite.id) }

      personal = %w[first_name ssn_last4 ssn_fingerprint]
      expect(link_signature.payload.except(*personal)).to eq(app_signature.payload.except(*personal))
      expect(link_signature.payload.keys).to match_array(app_signature.payload.keys)
      expect(link_signature.slice(:form_year, :form_template_sha256, :ceremony_version_id, :renderer_version, :signing_mode,
        :ssn_matched_record, :received_on)).to eq(app_signature.slice(:form_year, :form_template_sha256, :ceremony_version_id,
          :renderer_version, :signing_mode, :ssn_matched_record, :received_on))

      link_request = in_company { EmployeeChangeRequest.find_by!(employee_w4_signature_id: link_signature.id) }
      app_request = in_company { EmployeeChangeRequest.find_by!(employee_w4_signature_id: app_signature.id) }
      expect(link_request.slice(:request_kind, :status)).to eq(app_request.slice(:request_kind, :status))
      expect(link_request.proposed_changes.keys).to match_array(app_request.proposed_changes.keys)

      compared = %w[source receipt_method filing_status w4_step2_multiple_jobs w4_dependent_credit additional_withholding
        withholding_exempt w4_form_version effective_on]
      expect(apply!(link_signature).attributes.slice(*compared)).to eq(apply!(app_signature).attributes.slice(*compared))
    end

    it "lets the manager who sent the link review it" do
      invite, token = issue!
      session = verify(open_link(token))
      sign(session, fill_in(session))
      signature = in_company { EmployeeW4Signature.find_by!(employee_w4_invite_id: invite.id) }
      request = in_company { EmployeeChangeRequest.find_by!(employee_w4_signature_id: signature.id) }
      expect(in_company { request.reviewable_by?(admin) }).to be(true)
      expect(in_company { request.same_person_reviewer?(admin) }).to be(false)
    end

    it "closes the link once the worker uses the app" do
      _invite, token = issue!(twin)
      twin_link
      open_link(token)
      expect_unavailable
    end
  end
end
