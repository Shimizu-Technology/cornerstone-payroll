# frozen_string_literal: true

require "rails_helper"
require "pdf/reader"

RSpec.describe "Assisted in-person W-4 signing (W4-4b)", type: :request do
  include ActiveSupport::Testing::TimeHelpers
  include EmployeeLinkHelpers
  include W4ReviewSpecHelpers

  let(:company) { create(:company, demo: true, subdomain_slug: "assisted-w4-demo") }
  let(:real_company) { create(:company, demo: false, subdomain_slug: "assisted-w4-real") }
  let(:admin) { create(:user, role: :org_admin, organization: company.organization, company: company, name: "Facilitator Admin", clerk_id: "user_assisted_admin") }
  let(:second_reviewer) { create(:user, role: :org_admin, organization: company.organization, company: company, name: "Second Reviewer", clerk_id: "user_assisted_reviewer2") }
  let(:client_manager) do
    create(:user, :with_client_assignment, role: :client, client_access_level: :manager, organization: company.organization, company: company,
      name: "Client Manager", clerk_id: "user_assisted_client_mgr")
  end
  let(:client_viewer) do
    create(:user, :with_client_assignment, role: :client, client_access_level: :viewer, organization: company.organization, company: company,
      name: "Client Viewer", clerk_id: "user_assisted_client_viewer")
  end
  let(:employee) do
    create(:employee, company: company, first_name: "Ana", middle_name: "Maria", last_name: "D’Áñon-Cruz",
      name_suffix: "Jr.", email: nil, ssn_encrypted: "900-43-4040", hire_date: Date.new(2026, 5, 1))
  end

  let(:storage) { instance_double(R2StorageService) }
  let(:objects) { {} }
  let(:clerk_client) { instance_double(ClerkInvitationService) }
  let(:identity_entries) do
    {
      first_name: "Ana",
      middle_initial: "M",
      last_name: "D’Áñon-Cruz",
      address_line1: "101 Sample St",
      city: "Agana",
      state: "GU",
      zip: "96910",
      nonresident_alien: false,
      exempt_intent: false
    }
  end

  around { |example| travel_to(Time.utc(2026, 6, 20, 17, 45)) { example.run } }

  before do
    https!
    company.client_operating_profiles.create!(
      effective_on: PayrollBusinessClock.today, version: 1, offering: "payroll_service", hours_source: "manual",
      employee_portal_enabled: false
    )
    stub_w4_fingerprint_key!
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("DEPLOYMENT_ENV").and_return(nil)
    allow(ENV).to receive(:[]).with(AssistedW4ProxyIp::SECRET_ENV).and_return("synthetic proxy secret")
    allow(ENV).to receive(:[]).with(W4GoLiveGates::DRT_REFERENCE_ENV).and_return(nil)
    allow(DemoOutbound).to receive(:allowed?).and_return(true)
    allow(MfaPolicy).to receive(:enabled?).and_return(true)
    allow(R2StorageService).to receive(:new).and_return(storage)
    allow(storage).to receive(:upload_immutable_private) { |key, bytes, **| objects[key] = bytes; key }
    allow(storage).to receive(:download_with_limit) { |key, **| objects[key] }
    allow(storage).to receive(:delete) { |key| objects.delete(key) }
    allow(ClerkInvitationService).to receive(:new).and_return(clerk_client)
    allow(clerk_client).to receive(:revoke_and_confirm_session).and_return({ confirmed: true, status: "revoked" })
  end

  def auth_headers(actor, company_id: company.id, sid: "sess_#{actor.id}", fva: [ 0, 1 ])
    bearer(actor.clerk_id, sid: sid, fva: fva, two_factor_enabled: true)
      .merge("X-Company-Id" => company_id.to_s)
  end

  def fresh_claims(actor, fva: [ 0, 1 ])
    { "sub" => actor.clerk_id, "iat" => Time.current.to_i, "fva" => fva, "two_factor_enabled" => true }
  end

  def enable_assisted_w4!(target_company = company, actor = admin)
    enable_w4_review!(target_company, actor)
    ModuleSwitch.turn_on!(
      target_company,
      "hr.w4_assisted_signing",
      actor: actor,
      expected_id: nil,
      session_claims: fresh_claims(actor)
    )
  end

  def launch_session(actor: admin, audience: :admin, id_type: "guam_driver_license", attestation: true, form_year: 2026, sid: "sess_#{actor.id}_#{SecureRandom.hex(4)}", extra_headers: {})
    path = audience == :admin ?
      "/api/v1/admin/employees/#{employee.id}/w4_assisted_sessions" :
      "/api/v1/client/employees/#{employee.id}/w4_assisted_sessions"
    post path,
      params: { form_year: form_year, assisted_id_type: id_type, attestation_confirmed: attestation },
      headers: auth_headers(actor, sid: sid).merge(extra_headers),
      as: :json
  end

  def redeem_grant(grant, cookie: nil)
    headers = { "X-Assisted-W4-Grant" => grant }
    headers["Cookie"] = cookie if cookie
    post "/api/v1/assisted_w4/sessions/redeem",
      headers: headers,
      as: :json
  end

  def ack_session(session_token)
    post "/api/v1/assisted_w4/sessions/ack",
      headers: { "X-Assisted-W4-Session" => session_token },
      as: :json
  end

  def step_request(token, step:, w4_entries:, ssn: nil, extra_params: {}, extra_headers: {})
    patch "/api/v1/assisted_w4/sessions/step",
      params: { step: step, w4_entries: w4_entries, ssn: ssn }.compact.merge(extra_params),
      headers: { "X-Assisted-W4-Session" => token }.merge(extra_headers),
      as: :json
  end

  def complete_steps_to_sign!(token, overrides: {})
    accumulated = identity_entries.merge(overrides.fetch(:identity, {}))
    step_request(token, step: "identity", w4_entries: accumulated, ssn: "900-43-4040")
    expect(response).to have_http_status(:ok), response.body

    accumulated = response.parsed_body.dig("data", "entries").merge("filing_status" => "married").merge(overrides.fetch(:filing, {}))
    step_request(token, step: "filing", w4_entries: accumulated)
    expect(response).to have_http_status(:ok), response.body

    accumulated = response.parsed_body.dig("data", "entries").merge("w4_step2_multiple_jobs" => true).merge(overrides.fetch(:jobs, {}))
    step_request(token, step: "jobs", w4_entries: accumulated)
    expect(response).to have_http_status(:ok), response.body

    accumulated = response.parsed_body.dig("data", "entries").merge("step3_children_credit" => "2200.00", "w4_dependent_credit" => "2210.25").merge(overrides.fetch(:credits, {}))
    step_request(token, step: "credits", w4_entries: accumulated)
    expect(response).to have_http_status(:ok), response.body

    accumulated = response.parsed_body.dig("data", "entries").merge("additional_withholding" => "15.00").merge(overrides.fetch(:adjustments, {}))
    step_request(token, step: "adjustments", w4_entries: accumulated)
    expect(response).to have_http_status(:ok), response.body

    accumulated = response.parsed_body.dig("data", "entries").merge("withholding_exempt" => false).merge(overrides.fetch(:exempt, {}))
    step_request(token, step: "exempt", w4_entries: accumulated)
    expect(response).to have_http_status(:ok), response.body

    accumulated = response.parsed_body.dig("data", "entries")
    step_request(token, step: "review", w4_entries: accumulated)
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body.fetch("data")
  end

  describe "module switch gates" do
    it "refuses turning on assisted signing without company-specific counsel approval" do
      real_admin = create(:user, role: :org_admin, organization: real_company.organization, company: real_company)
      enable_w4_review!(real_company, real_admin)
      allow(ENV).to receive(:[]).with(W4GoLiveGates::DRT_REFERENCE_ENV).and_return("synthetic DRT record")

      expect do
        ModuleSwitch.turn_on!(
          real_company,
          "hr.w4_assisted_signing",
          actor: real_admin,
          expected_id: nil,
          session_claims: fresh_claims(real_admin)
        )
      end.to raise_error(ModuleSwitch::NotReady) { |error| expect(error.failures.map(&:key)).to eq([ "counsel_assisted_text" ]) }
    end

    it "activates for a real company with approved text, a recorded DRT answer and a fresh second factor" do
      real_admin = create(:user, role: :org_admin, organization: real_company.organization, company: real_company)
      enable_w4_review!(real_company, real_admin)
      allow(ENV).to receive(:[]).with(W4GoLiveGates::DRT_REFERENCE_ENV).and_return("synthetic DRT record")
      W4CeremonyVersion.create!(company: real_company, ceremony_kind: "assisted_in_person",
        version: "assisted-approved-example", text: W4AssistedSigning::DRAFT_TEXT, status: "approved",
        approved_at: 1.day.ago, approval_reference: "Synthetic counsel approval")

      result = ModuleSwitch.turn_on!(real_company, W4AssistedSigning::SWITCH_KEY, actor: real_admin, expected_id: nil,
        session_claims: fresh_claims(real_admin))
      expect(result.checks.pluck("key")).to contain_exactly("w4_digital", "drt_answer", "counsel_assisted_text", "lock_in_guard", "assisted_proxy")
    end

    it "requires a fresh facilitator second factor for real assisted signing even when global MFA is off" do
      real_admin = create(:user, role: :org_admin, organization: real_company.organization, company: real_company, clerk_id: "user_real_w4_facilitator")
      real_employee = create(:employee, company: real_company, ssn_encrypted: "900-43-4040")
      enable_w4_review!(real_company, real_admin)
      allow(ENV).to receive(:[]).with(W4GoLiveGates::DRT_REFERENCE_ENV).and_return("synthetic DRT record")
      W4CeremonyVersion.create!(company: real_company, ceremony_kind: "assisted_in_person",
        version: "assisted-approved-example", text: W4AssistedSigning::DRAFT_TEXT, status: "approved",
        approved_at: 1.day.ago, approval_reference: "Synthetic counsel approval")
      ModuleSwitch.turn_on!(real_company, W4AssistedSigning::SWITCH_KEY, actor: real_admin, expected_id: nil,
        session_claims: fresh_claims(real_admin))

      allow(MfaPolicy).to receive(:enabled?).and_return(false)
      post "/api/v1/admin/employees/#{real_employee.id}/w4_assisted_sessions",
        headers: auth_headers(real_admin, company_id: real_company.id, fva: [ 0, -1 ]),
        params: { form_year: 2026, assisted_id_type: "guam_driver_license", attestation_confirmed: true }, as: :json
      expect(response).to have_http_status(:forbidden), response.body
      expect(response.parsed_body.dig("clerk_error", "metadata", "reverification", "level")).to eq("second_factor")
      expect(EmployeeW4AssistedSession.where(company: real_company)).to be_empty
    end

    it "reports the missing W4-5 lock-in schema before activation or launch" do
      enable_w4_review!(company, admin)
      allow(EmployeeWithholdingLetter).to receive(:table_exists?).and_return(false)
      expect do
        ModuleSwitch.turn_on!(company, W4AssistedSigning::SWITCH_KEY, actor: admin, expected_id: nil,
          session_claims: fresh_claims(admin))
      end.to raise_error(ModuleSwitch::NotReady) { |error| expect(error.failures.map(&:key)).to eq([ "lock_in_guard" ]) }

      CompanyModuleSwitch.create!(company: company, key: W4AssistedSigning::SWITCH_KEY, turned_on_at: Time.current, turned_on_by: admin)
      launch_session
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.fetch("code")).to eq("w4_lock_in_guard_unavailable")
    end

    it "shows the computed readiness and rejects operator-supplied approval claims" do
      enable_w4_review!(company, admin)
      path = "/api/v1/admin/companies/#{company.id}/module_switches"
      get path, headers: auth_headers(admin)
      expect(response).to have_http_status(:ok)
      assisted = response.parsed_body.dig("w4_readiness", "assisted_in_person").index_by { |check| check.fetch("key") }
      expect(assisted.values.pluck("status")).to all(eq("passed"))
      expect(assisted.fetch("counsel_assisted_text").fetch("detail")).to include("Demo approval")

      allow(ENV).to receive(:[]).with(AssistedW4ProxyIp::SECRET_ENV).and_return(nil)
      patch path, params: { key: W4AssistedSigning::SWITCH_KEY, on: true, expected_id: nil,
        checks: { "assisted_proxy" => "Configured" } }, headers: auth_headers(admin), as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include("code" => "w4_go_live_not_ready",
        "failing_checks" => [ hash_including("key" => "assisted_proxy", "status" => "failed") ])
    end

    it "requires fresh admin second factor and parent hr.w4_digital on demo companies, and cascades close from parent/grandparent" do
      expect do
        ModuleSwitch.turn_on!(
          company,
          "hr.w4_assisted_signing",
          actor: admin,
          expected_id: nil,
          session_claims: fresh_claims(admin)
        )
      end.to raise_error(ModuleSwitch::Invalid, /Turn on Digital W-4/)

      enable_w4_review!(company, admin)
      expect do
        ModuleSwitch.turn_on!(
          company,
          "hr.w4_assisted_signing",
          actor: admin,
          expected_id: nil,
          session_claims: fresh_claims(admin, fva: [ 0, -1 ])
        )
      end.to raise_error(ModuleSwitch::StepUpRequired)

      ModuleSwitch.turn_on!(
        company,
        "hr.w4_assisted_signing",
        actor: admin,
        expected_id: nil,
        session_claims: fresh_claims(admin)
      )
      expect(ModuleSwitch.on?(company, "hr.w4_assisted_signing")).to be(true)

      # Turning off grandparent hr.w4_summary closes hr.w4_digital AND hr.w4_assisted_signing.
      summary_switch = CompanyModuleSwitch.where(company: company, key: "hr.w4_summary").open.first!
      ModuleSwitch.turn_off!(company, "hr.w4_summary", actor: admin, expected_id: summary_switch.id, reason: "Closing W-4 family")
      expect(ModuleSwitch.on?(company, "hr.w4_digital")).to be(false)
      expect(ModuleSwitch.on?(company, "hr.w4_assisted_signing")).to be(false)
    end

    it "returns 404 when hr.w4_assisted_signing is off, including for copy listing and issuance" do
      enable_w4_review!(company, admin)
      ModuleSwitch.turn_on!(company, "hr.checklists", actor: admin, expected_id: nil, checks: {})
      ModuleSwitch.turn_on!(company, "hr.checklists.client_view", actor: admin, expected_id: nil, checks: { "staff_script" => "Passed" })
      paper_election = EmployeeW4Election.create!(
        company: company,
        employee: employee,
        received_on: Date.new(2026, 6, 10),
        effective_on: Date.new(2026, 6, 15),
        w4_signed_on: Date.new(2026, 6, 9),
        filing_status: "single",
        w4_step2_multiple_jobs: false,
        w4_dependent_credit: 0,
        additional_withholding: 0,
        w4_form_version: "2026",
        source: "paper",
        receipt_method: "paper",
        reason: "Synthetic paper W-4 while assisted signing is off"
      )

      get "/api/v1/admin/employees/#{employee.id}/w4_assisted_sessions/eligibility",
        headers: auth_headers(admin)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body.fetch("code")).to eq("module_switched_off")

      get "/api/v1/admin/employees/#{employee.id}/w4_assisted_sessions/copies",
        headers: auth_headers(admin)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body.fetch("code")).to eq("module_switched_off")

      post "/api/v1/admin/employees/#{employee.id}/w4_assisted_sessions/in_person_copy",
        params: { election_id: paper_election.id, assisted_id_type: "us_passport", id_checked_confirmed: true },
        headers: auth_headers(admin),
        as: :json
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body.fetch("code")).to eq("module_switched_off")

      get "/api/v1/client/employees/#{employee.id}/w4_assisted_sessions/copies",
        headers: auth_headers(client_manager)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body.fetch("code")).to eq("module_switched_off")

      post "/api/v1/client/employees/#{employee.id}/w4_assisted_sessions/in_person_copy",
        params: { election_id: paper_election.id, assisted_id_type: "guam_driver_license", id_checked_confirmed: true },
        headers: auth_headers(client_manager),
        as: :json
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body.fetch("code")).to eq("module_switched_off")
      expect(AuditLog.where(action: "employee_w4#in_person_copy_issued")).to be_empty
    end

    it "refuses launch, redeem, step, sign, and copy issuance without a DRT answer even with the switch and approved text" do
      real_admin = create(:user, role: :org_admin, organization: real_company.organization, company: real_company,
        name: "Real Admin", clerk_id: "user_real_assisted_admin")
      create(:user, role: :org_admin, organization: real_company.organization, company: real_company,
        name: "Real Reviewer", clerk_id: "user_real_assisted_reviewer")
      real_employee = create(:employee, company: real_company, first_name: "Ana", middle_name: "Maria", last_name: "Danon Cruz",
        email: nil, ssn_encrypted: "900-43-4040", hire_date: Date.new(2026, 5, 1))
      enable_w4_review!(real_company, real_admin)
      # Simulate a configuration restore leaving an open switch row + approved ceremony on a real company.
      CompanyModuleSwitch.create!(
        company: real_company,
        key: "hr.w4_assisted_signing",
        turned_on_at: Time.current,
        turned_on_by: real_admin
      )
      real_ceremony = W4CeremonyVersion.create!(
        company: real_company,
        ceremony_kind: "assisted_in_person",
        version: "assisted-approved-restored",
        text: W4AssistedSigning::DRAFT_TEXT,
        status: "approved",
        approved_at: 1.day.ago,
        approval_reference: "Simulated restored approval"
      )
      paper_election = EmployeeW4Election.create!(
        company: real_company,
        employee: real_employee,
        received_on: Date.new(2026, 6, 10),
        effective_on: Date.new(2026, 6, 15),
        w4_signed_on: Date.new(2026, 6, 9),
        filing_status: "single",
        w4_step2_multiple_jobs: false,
        w4_dependent_credit: 0,
        additional_withholding: 0,
        w4_form_version: "2026",
        source: "paper",
        receipt_method: "paper",
        reason: "Real company paper W-4"
      )

      expect(ModuleSwitch.on?(real_company, "hr.w4_assisted_signing")).to be(true)

      get "/api/v1/companies", headers: auth_headers(real_admin, company_id: real_company.id)
      expect(response).to have_http_status(:ok)
      listed = response.parsed_body.fetch("companies").find { |c| c["id"] == real_company.id }
      expect(listed["w4_assisted_signing_enabled"]).to be_falsey

      # Eligibility, launch, copies, and in_person_copy are all refused with the same DRT code.
      get "/api/v1/admin/employees/#{real_employee.id}/w4_assisted_sessions/eligibility",
        headers: auth_headers(real_admin, company_id: real_company.id)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.fetch("code")).to eq("w4_drt_answer_missing")

      post "/api/v1/admin/employees/#{real_employee.id}/w4_assisted_sessions",
        params: { form_year: 2026, assisted_id_type: "guam_driver_license", attestation_confirmed: true },
        headers: auth_headers(real_admin, company_id: real_company.id),
        as: :json
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.fetch("code")).to eq("w4_drt_answer_missing")
      expect(response.headers["Set-Cookie"]).to be_nil

      get "/api/v1/admin/employees/#{real_employee.id}/w4_assisted_sessions/copies",
        headers: auth_headers(real_admin, company_id: real_company.id)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.fetch("code")).to eq("w4_drt_answer_missing")

      post "/api/v1/admin/employees/#{real_employee.id}/w4_assisted_sessions/in_person_copy",
        params: { election_id: paper_election.id, assisted_id_type: "us_passport", id_checked_confirmed: true },
        headers: auth_headers(real_admin, company_id: real_company.id),
        as: :json
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.fetch("code")).to eq("w4_drt_answer_missing")

      # Even if pending or active session rows somehow existed on the real company, redeem, step, and sign are refused.
      now = Time.current
      raw_grant = SecureRandom.urlsafe_base64(32)
      pending_session = EmployeeW4AssistedSession.create!(
        company: real_company,
        employee: real_employee,
        form_kind: "w4",
        form_year: 2026,
        assisted_by_user: real_admin,
        assisted_by_role: "cornerstone_staff",
        launch_grant_digest: Digest::SHA256.hexdigest(raw_grant),
        launch_grant_expires_at: now + 2.minutes,
        assisted_id_type: "guam_driver_license",
        assisted_id_attested_at: now,
        manager_step_up_at: now,
        manager_auth_level: "second_factor",
        manager_clerk_session_id: "sess_real_forced",
        manager_session_ref_sha256: Digest::SHA256.hexdigest("sess_real_forced"),
        device_ip_address: "127.0.0.1",
        device_user_agent: "RSpec",
        status: "pending_handoff",
        started_at: now,
        expires_at: now + 30.minutes,
        visited_steps: {}
      )
      cookie_response = ActionDispatch::Response.new
      AssistedW4Handoff.issue_cookie(cookie_response, raw_grant)
      redeem_grant(raw_grant, cookie: cookie_response.headers.fetch("Set-Cookie").split(";").first)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.fetch("code")).to eq("w4_drt_answer_missing")

      raw_token = SecureRandom.urlsafe_base64(32)
      pending_session.update!(
        status: "active",
        redemption_attempted_at: now,
        launch_grant_redeemed_at: now,
        handoff_locked_at: now,
        last_activity_at: now,
        idle_expires_at: now + 15.minutes,
        session_token_digest: Digest::SHA256.hexdigest(raw_token),
        manager_clerk_session_id: nil,
        visited_steps: W4AssistedSigning::STEPS.index_with { now.utc.iso8601(6) },
        reviewed_payload_sha256: "a" * 64
      )
      step_request(raw_token, step: "identity", w4_entries: identity_entries, ssn: "900-43-4040")
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.fetch("code")).to eq("w4_drt_answer_missing")

      post "/api/v1/assisted_w4/sessions/sign",
        params: {
          w4_entries: identity_entries,
          payload_sha256: "a" * 64,
          ceremony_version_id: real_ceremony.id.to_s,
          ceremony_digest: real_ceremony.digest,
          typed_name: "Ana M. Danon Cruz"
        },
        headers: { "X-Assisted-W4-Session" => raw_token },
        as: :json
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.fetch("code")).to eq("w4_drt_answer_missing")
      expect(EmployeeW4Signature.where(company: real_company)).to be_empty
      expect(AuditLog.where(company_id: real_company.id, action: "employee_w4#in_person_copy_issued")).to be_empty
    end
  end

  describe "client in-person copy under Clerk Sign in as" do
    def sign_in_as_headers(actor)
      bearer(actor.clerk_id, sid: "sess_#{actor.id}", fva: [ 0, 1 ], two_factor_enabled: true,
        act: { "sub" => "user_staff_impersonator" }).merge("X-Company-Id" => company.id.to_s)
    end

    def request_in_person_copy(headers)
      post "/api/v1/client/employees/#{employee.id}/w4_assisted_sessions/in_person_copy",
        params: { election_id: 0, assisted_id_type: "guam_driver_license", id_checked_confirmed: true },
        headers: headers, as: :json
    end

    it "is refused with the form gate off and on, and a real manager isn't refused for it" do
      enable_assisted_w4!

      request_in_person_copy(sign_in_as_headers(client_manager))
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to include("code" => "client_manager_impersonated")

      request_in_person_copy(auth_headers(client_manager))
      expect(response.parsed_body["code"]).not_to eq("client_manager_impersonated")

      ModuleSwitch.turn_on!(company, "hr.checklists", actor: admin, expected_id: nil, checks: {})
      ModuleSwitch.turn_on!(company, ModuleSwitch::FORM_REQUESTS_KEY, actor: admin, expected_id: nil,
        checks: { "manager_two_step" => "Synthetic", "manager_walkthrough" => "Synthetic" }, session_claims: fresh_claims(admin))

      request_in_person_copy(sign_in_as_headers(client_manager))
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to include("code" => "client_manager_impersonated")
      expect(AuditLog.where(action: "employee_w4#in_person_copy_issued")).to be_empty
    end
  end

  context "when hr.w4_assisted_signing is enabled on a demo company" do
    before do
      second_reviewer
      enable_assisted_w4!(company, admin)
    end

    describe "the facilitator ID-check IP behind the staff proxy" do
      let(:proxy_secret) { "synthetic assisted W-4 proxy key" }
      let(:client_ip) { "2001:db8::42" }
      let(:edge_ip) { "203.0.113.10" }
      let(:claims) do
        {
          "iss" => "netlify", "exp" => 30.seconds.from_now.to_i, "ip" => client_ip,
          "deploy_context" => "production", "netlify_id" => "1b8a6258-1c42-4257-aed5-84616b44b504"
        }
      end
      let(:token) { JWT.encode(claims, proxy_secret, "HS256") }

      before do
        allow(ENV).to receive(:[]).and_call_original
        allow(ENV).to receive(:[]).with("ASSISTED_W4_PROXY_SIGNING_SECRET").and_return(proxy_secret)
      end

      def expect_launch_ips(assertion, expected_ip:, audience: :admin)
        launch_session(actor: audience == :admin ? admin : client_manager, audience: audience, extra_headers: {
          "REMOTE_ADDR" => edge_ip,
          "X-Nf-Client-Connection-Ip" => "198.51.100.80",
          "X-Assisted-W4-Proxy-Assertion" => assertion
        }.compact)
        expect(response).to have_http_status(:created)
        session = EmployeeW4AssistedSession.find_by!(employee: employee)
        audit_log = AuditLog.find_by!(action: "employee_w4#assisted_launched",
          record_type: "EmployeeW4AssistedSession", record_id: session.id)
        expect(session.device_ip_address.to_s).to eq(expected_ip)
        expect(audit_log.ip_address.to_s).to eq(expected_ip)
      end

      %i[admin client].each do |audience|
        it "records the signed IP on the #{audience} launch" do
          expect_launch_ips(token, expected_ip: client_ip, audience: audience)
        end
      end

      it "falls back to the connection IP with an unsigned client-IP header" do
        expect_launch_ips(nil, expected_ip: edge_ip)
      end

      it "refuses launching when the proxy secret is absent" do
        allow(ENV).to receive(:[]).with("ASSISTED_W4_PROXY_SIGNING_SECRET").and_return(nil)
        launch_session(extra_headers: { "X-Assisted-W4-Proxy-Assertion" => token })
        expect(response).to have_http_status(:forbidden)
        expect(response.parsed_body.fetch("code")).to eq("w4_assisted_proxy_unavailable")
      end

      it "refuses an unsigned production handoff" do
        allow(ENV).to receive(:[]).with("DEPLOYMENT_ENV").and_return("production")
        launch_session
        expect(response).to have_http_status(:forbidden)
        expect(response.parsed_body.fetch("code")).to eq("w4_assisted_proxy_unverified")
        expect(EmployeeW4AssistedSession.open_sessions).to be_empty
      end

      it "keeps the handoff cookie and grant when a production redemption has no verified proxy" do
        launch_session
        expect(response).to have_http_status(:created), response.body
        grant = response.parsed_body.dig("data", "launch_grant")
        cookie = response.headers.fetch("Set-Cookie").split(";").first
        allow(ENV).to receive(:[]).with("DEPLOYMENT_ENV").and_return("production")

        redeem_grant(grant, cookie: cookie)
        expect(response).to have_http_status(:forbidden)
        expect(response.parsed_body.fetch("code")).to eq("w4_assisted_proxy_unverified")
        expect(response.headers["Set-Cookie"]).to be_nil
        expect(EmployeeW4AssistedSession.open_sessions.sole).to be_pending_handoff

        post "/api/v1/assisted_w4/sessions/redeem",
          headers: { "X-Assisted-W4-Grant" => grant, "Cookie" => cookie, "X-Assisted-W4-Proxy-Assertion" => token }, as: :json
        expect(response).to have_http_status(:ok), response.body
      end

      %w[local staging].each do |deployment|
        it "requires no production proxy assertion in the isolated #{deployment} deployment" do
          allow(ENV).to receive(:[]).with("DEPLOYMENT_ENV").and_return(deployment)
          request = ActionDispatch::Request.new(Rack::MockRequest.env_for("/api/v1/assisted_w4/sessions/redeem", method: "POST"))
          expect(AssistedW4ProxyIp.require_verified_ip!(request)).to be_nil
        end
      end

      it "falls back for a forged signature" do
        forged = JWT.encode(claims, "synthetic wrong key", "HS256")
        expect_launch_ips(forged, expected_ip: edge_ip)
      end

      it "falls back for a malformed assertion header" do
        expect_launch_ips("invalid, #{token}", expected_ip: edge_ip)
      end

      {
        "expired signature" => { "exp" => 0 },
        "missing expiry" => { "exp" => nil },
        "unexpected issuer" => { "iss" => "other" },
        "unexpected site" => { "netlify_id" => "different-site" },
        "non-production deploy" => { "deploy_context" => "deploy-preview" },
        "missing IP claim" => { "ip" => nil },
        "IP list" => { "ip" => "198.51.100.20, 198.51.100.21" },
        "CIDR" => { "ip" => "198.51.100.20/24" }
      }.each do |description, overrides|
        it "falls back for a signed assertion with #{description}" do
          invalid = JWT.encode(claims.merge(overrides).compact, proxy_secret, "HS256")
          expect_launch_ips(invalid, expected_ip: edge_ip)
        end
      end
    end

    it "enforces pre-launch second-reviewer check for Cornerstone staff and allows once a second eligible reviewer exists" do
      second_reviewer.update!(active: false)

      get "/api/v1/admin/employees/#{employee.id}/w4_assisted_sessions/eligibility",
        headers: auth_headers(admin)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("data", "eligible")).to be(false)
      expect(response.parsed_body.dig("data", "second_reviewer_available")).to be(false)

      launch_session(actor: admin, audience: :admin)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("code")).to eq("w4_second_reviewer_required")

      # Client manager can still launch even when there is only one active Cornerstone staff user (admin can review).
      launch_session(actor: client_manager, audience: :client)
      expect(response).to have_http_status(:created)

      second_reviewer.update!(active: true)
      launch_session(actor: admin, audience: :admin)
      expect(response).to have_http_status(:created)
    end

    it "refuses read-only client viewers and support view-as sessions" do
      post "/api/v1/client/employees/#{employee.id}/w4_assisted_sessions",
        params: { form_year: 2026, assisted_id_type: "guam_driver_license", attestation_confirmed: true },
        headers: auth_headers(client_viewer),
        as: :json
      expect(response).to have_http_status(:forbidden)
    end

    it "completes end-to-end assisted signing for a worker with no account/email, writes zero drafts, excludes facilitator from review, and applies cleanly" do
      expect(EmployeeAccountLink.where(employee: employee)).to be_empty
      expect(employee.email).to be_nil

      # Staff facilitator launches grant.
      launch_session(actor: admin, audience: :admin, sid: "sess_admin_handoff")
      expect(response).to have_http_status(:created)
      expect(response.headers.fetch("Cache-Control")).to include("no-store")
      grant = response.parsed_body.dig("data", "launch_grant")
      expect(grant).to be_present
      handoff_cookie = response.headers.fetch("Set-Cookie").split(";").first

      # Manager Authorization header on /assisted_w4/sessions/* is rejected.
      post "/api/v1/assisted_w4/sessions/redeem",
        headers: { "X-Assisted-W4-Grant" => grant, "Authorization" => "Bearer fake" },
        as: :json
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.fetch("code")).to eq("w4_assisted_manager_auth_present")

      # Client-supplied identifiers are rejected anywhere in query or body.
      post "/api/v1/assisted_w4/sessions/redeem?employee_id=#{employee.id}",
        headers: { "X-Assisted-W4-Grant" => grant },
        as: :json
      expect(response).to have_http_status(:bad_request)
      expect(response.parsed_body.fetch("code")).to eq("w4_assisted_forbidden_params")

      # Redeem verifies Clerk revocation & read-back, clears manager_clerk_session_id, disconnects sockets, rotates token.
      expect(clerk_client).to receive(:revoke_and_confirm_session)
        .with("sess_admin_handoff", expected_user_id: admin.clerk_id)
        .and_return({ confirmed: true, status: "revoked" })
      expect(PayrollAccess::SessionRevoker).to receive(:disconnect_user).with(admin)

      redeem_grant(grant)
      expect(response).to have_http_status(:ok), "#{response.status}: #{response.body}"
      expect(response.headers.fetch("Cache-Control")).to include("no-store")
      redeemed = response.parsed_body.fetch("data")
      session_token = redeemed.fetch("session_token")
      expect(redeemed.fetch("identity_note")).to include("Facilitator Admin").and include("Guam Driver's License")

      # Even a replay with the expired cookie alongside the handle fails once redeemed.
      redeem_grant(grant, cookie: handoff_cookie)
      expect(response).to have_http_status(:gone)
      expect(response.parsed_body.fetch("code")).to eq("w4_assisted_grant_invalid")

      session_record = EmployeeW4AssistedSession.last
      expect(session_record.status).to eq("active")
      expect(session_record.manager_clerk_session_id).to be_nil

      # Skipping ahead to review without visiting earlier steps is rejected.
      step_request(session_token, step: "review", w4_entries: identity_entries)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body.fetch("code")).to eq("w4_unvisited_step")

      # Complete steps 1..review and confirm W4LockInGuard hook is called.
      expect(W4LockInGuard).to receive(:check!).at_least(:twice).and_call_original
      review_data = complete_steps_to_sign!(session_token)
      review = review_data.fetch("review")
      ceremony = review_data.fetch("ceremony")

      # Tampered payload_sha256 rejected.
      post "/api/v1/assisted_w4/sessions/sign",
        params: {
          w4_entries: review.fetch("entries"),
          payload_sha256: "0" * 64,
          ceremony_version_id: ceremony.fetch("id"),
          ceremony_digest: ceremony.fetch("digest"),
          typed_name: "Ana M. Danon Cruz"
        },
        headers: { "X-Assisted-W4-Session" => session_token },
        as: :json
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body.fetch("code")).to eq("w4_payload_changed")

      # Mismatched legal name rejected.
      post "/api/v1/assisted_w4/sessions/sign",
        params: {
          w4_entries: review.fetch("entries"),
          payload_sha256: review.fetch("payload_sha256"),
          ceremony_version_id: ceremony.fetch("id"),
          ceremony_digest: ceremony.fetch("digest"),
          typed_name: "Someone Else"
        },
        headers: { "X-Assisted-W4-Session" => session_token },
        as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("code")).to eq("w4_name_mismatch")

      # Valid sign succeeds and returns plain receipt (zero SSN, zero dollar amounts, zero PDF links).
      post "/api/v1/assisted_w4/sessions/sign",
        params: {
          w4_entries: review.fetch("entries"),
          payload_sha256: review.fetch("payload_sha256"),
          ceremony_version_id: ceremony.fetch("id"),
          ceremony_digest: ceremony.fetch("digest"),
          typed_name: "Ana M. Danon Cruz"
        },
        headers: { "X-Assisted-W4-Session" => session_token },
        as: :json
      expect(response).to have_http_status(:created), response.body
      receipt = response.parsed_body.fetch("data")
      expect(receipt.keys).to match_array(%w[received_on facilitator_name expected_pay_date apply_by_pay_date due_on])
      expect(response.body).not_to include("4040")
      expect(response.body).not_to include("2200")
      expect(response.body).not_to include("married")

      # Zero rows written to employee_w4_drafts!
      expect(EmployeeW4Draft.where(employee: employee).count).to eq(0)

      # Signature and session recorded cleanly.
      signature = EmployeeW4Signature.where(employee: employee).last
      expect(signature.signing_mode).to eq("assisted_in_person")
      expect(signature.user_id).to be_nil
      expect(signature.employee_account_link_id).to be_nil
      expect(signature.second_factor_verified_at).to be_nil
      expect(signature.assisted_by_user_id).to eq(admin.id)
      expect(signature.assisted_id_type).to eq("guam_driver_license")
      expect(session_record.reload.status).to eq("completed")

      # Reusing session token after signing fails.
      step_request(session_token, step: "identity", w4_entries: identity_entries)
      expect(response).to have_http_status(:gone)

      # Facilitator cannot review, apply, or invalidate their own facilitated W-4.
      change_request = EmployeeChangeRequest.w4.find_by!(employee_w4_signature_id: signature.id)
      get "/api/v1/admin/w4_reviews/#{change_request.id}", headers: auth_headers(admin)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("data", "can_review")).to be(false)
      expect(response.parsed_body.dig("data", "assisted_details", "facilitator_name")).to eq("Facilitator Admin")

      post "/api/v1/admin/w4_reviews/#{change_request.id}/apply",
        params: { effective_on: Date.new(2026, 7, 1).iso8601 },
        headers: auth_headers(admin),
        as: :json
      expect(response).to have_http_status(:forbidden)

      post "/api/v1/admin/w4_reviews/#{change_request.id}/invalid",
        params: { reason: "identity_doubt" },
        headers: auth_headers(admin),
        as: :json
      expect(response).to have_http_status(:forbidden)

      # Second reviewer CAN review and apply -> election gets source=employee_esigned, receipt_method=assisted_esign.
      get "/api/v1/admin/w4_reviews/#{change_request.id}", headers: auth_headers(second_reviewer)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("data", "can_review")).to be(true)
      target = response.parsed_body.dig("data", "timing", "targets").first

      post "/api/v1/admin/w4_reviews/#{change_request.id}/apply",
        params: { effective_on: target.fetch("effective_on"), target_pay_date: target["pay_date"].to_s },
        headers: auth_headers(second_reviewer),
        as: :json
      expect(response).to have_http_status(:ok), "#{response.status}: #{response.body}"

      election = employee.employee_w4_elections.order(:id).last
      expect(election.source).to eq("employee_esigned")
      expect(election.receipt_method).to eq("assisted_esign")
      expect(election.filing_status).to eq("married")

      # Agency copy renders cleanly without crashing on nil second_factor_verified_at.
      post "/api/v1/admin/w4_reviews/#{change_request.id}/agency_copy",
        headers: auth_headers(second_reviewer)
      expect(response).to have_http_status(:ok)
      agency_text = PDF::Reader.new(StringIO.new(response.body)).pages.map(&:text).join("\n")
      expect(agency_text).to include("900-43-4040")
      expect(agency_text).to include("In-person assisted")
      expect(agency_text).to include("Guam Driver's License")

      # Later Employee App account activation shows the employee's assisted-signed W-4 copy.
      company.client_operating_profiles.last.update!(
        employee_portal_enabled: true,
        options: { "subdomain_enabled" => true, "employee_portal" => { "features" => { "tax_forms" => true } } }
      )
      company.reload
      activate_employee_app!(company)
      EmployeeAppSwitch::Enforcement.reset_cache!
      portal_user = create(:user, role: :portal_employee, organization: company.organization, company: company, clerk_id: "user_later_portal")
      link = EmployeeAccountLink.create!(company: company, employee: employee, user: portal_user, status: "active")
      allow(EmployeeAppSwitch::Enforcement).to receive(:demo_request_allowed?).and_return(true)
      allow(EmployeeAppSwitch::Enforcement).to receive(:app_open?).and_return(true)
      allow(EmployeeLinks).to receive(:demo_request_allowed?).and_return(true)
      origin = "https://assisted-w4-demo.shimizu-technology.com"
      get "/api/v1/employee/w4",
        headers: bearer(portal_user.clerk_id, azp: origin, fva: [ 0, 1 ], two_factor_enabled: true)
          .merge("Origin" => origin, "X-Employee-Link-Id" => link.id.to_s)
      expect(response).to have_http_status(:ok), "#{response.status}: #{response.body}"
      expect(response.parsed_body.fetch("signatures").map { |s| s.fetch("id") }).to include(signature.id.to_s)
    end

    it "fails closed and cancels the grant when server-side Clerk revocation cannot be confirmed" do
      launch_session(actor: admin, audience: :admin, sid: "sess_unrevoked")
      grant = response.parsed_body.dig("data", "launch_grant")

      allow(clerk_client).to receive(:revoke_and_confirm_session)
        .and_return({ confirmed: false, error: "Clerk session status is still active" })

      redeem_grant(grant)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.fetch("code")).to eq("facilitator_session_not_revoked")

      session = EmployeeW4AssistedSession.last
      expect(session.status).to eq("cancelled")
      expect(session.end_reason).to eq("facilitator_session_not_revoked")
      expect(session.session_token_digest).to be_nil
      expect(session.manager_clerk_session_id).to be_nil
    end

    it "allows only one winner during concurrent grant redemption while Phase B Clerk revocation is in flight" do
      launch_session(actor: admin, audience: :admin, sid: "sess_race")
      grant = response.parsed_body.dig("data", "launch_grant")
      session_record = EmployeeW4AssistedSession.last

      racer_error = nil
      allow(clerk_client).to receive(:revoke_and_confirm_session) do
        # Simulate a second caller racing during external Clerk I/O after Phase A claimed redemption_attempted_at.
        begin
          W4AssistedSigning.redeem!(session_id: session_record.id, company_id: company.id, clerk_client: clerk_client)
        rescue W4EmployeeEntries::Error => error
          racer_error = error
        end
        { confirmed: true, status: "revoked" }
      end

      redeem_grant(grant)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("data", "session_token")).to be_present
      expect(racer_error).to be_a(W4EmployeeEntries::Error)
      expect(racer_error.code).to eq("w4_assisted_grant_invalid")
      expect(racer_error.status).to eq(:gone)
    end

    it "revokes prior open grant on replacement launch and aborts grant on client signout failure" do
      launch_session(actor: admin, audience: :admin)
      first_grant = response.parsed_body.dig("data", "launch_grant")
      first_session = EmployeeW4AssistedSession.last

      launch_session(actor: admin, audience: :admin)
      second_grant = response.parsed_body.dig("data", "launch_grant")

      expect(first_session.reload.status).to eq("replaced")
      expect(first_session.end_reason).to eq("replaced")
      expect(first_session.manager_clerk_session_id).to be_nil

      redeem_grant(first_grant)
      expect(response).to have_http_status(:gone)

      post "/api/v1/assisted_w4/sessions/abort",
        params: { reason: "signout_failed" },
        headers: { "X-Assisted-W4-Grant" => second_grant },
        as: :json
      expect(response).to have_http_status(:no_content)

      second_session = EmployeeW4AssistedSession.last
      expect(second_session.status).to eq("cancelled")
      expect(second_session.end_reason).to eq("signout_failed")
    end

    it "enforces 5-attempt SSN lockout, W4LockInGuard hook, idle timeout, hard timeout, and cancel" do
      launch_session(actor: admin, audience: :admin)
      redeem_grant(response.parsed_body.dig("data", "launch_grant"))
      token = response.parsed_body.dig("data", "session_token")

      # 5 mismatched SSN attempts -> 6th hits 429 lockout.
      5.times do
        step_request(token, step: "identity", w4_entries: identity_entries, ssn: "900-43-9999")
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body.fetch("code")).to eq("w4_ssn_mismatch")
      end
      step_request(token, step: "identity", w4_entries: identity_entries, ssn: "900-43-4040")
      expect(response).to have_http_status(:too_many_requests)
      expect(response.parsed_body.fetch("code")).to eq("w4_ssn_attempt_limit")

      # Clear lockout audit logs to test W4LockInGuard and timeouts.
      with_audit_log_owner_escape_hatch { AuditLog.where(action: W4AssistedSigning::SSN_MISMATCH_ACTION).delete_all }
      allow(W4LockInGuard).to receive(:check!)
        .and_raise(W4LockInGuard::Decrease, W4LockInGuard::DRAFT_MESSAGE)

      step_request(token, step: "identity", w4_entries: identity_entries, ssn: "900-43-4040")
      expect(response).to have_http_status(:ok)
      %w[filing jobs credits adjustments exempt].each do |st|
        payload = response.parsed_body.dig("data", "entries").merge(
          "filing_status" => "single", "w4_step2_multiple_jobs" => false, "withholding_exempt" => false
        )
        step_request(token, step: st, w4_entries: payload)
        expect(response).to have_http_status(:ok), "#{response.status}: #{response.body}"
      end
      step_request(token, step: "review", w4_entries: response.parsed_body.dig("data", "entries"))
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("code")).to eq(W4LockInGuard::CODE)

      # Cancel revokes session.
      post "/api/v1/assisted_w4/sessions/cancel", headers: { "X-Assisted-W4-Session" => token }, as: :json
      expect(response).to have_http_status(:no_content)
      step_request(token, step: "identity", w4_entries: identity_entries)
      expect(response).to have_http_status(:gone)

      # Idle 15-minute expiry (after client acknowledges handoff).
      launch_session(actor: admin, audience: :admin)
      redeem_grant(response.parsed_body.dig("data", "launch_grant"))
      idle_token = response.parsed_body.dig("data", "session_token")
      ack_session(idle_token)
      expect(response).to have_http_status(:ok)
      travel 16.minutes
      step_request(idle_token, step: "identity", w4_entries: identity_entries, ssn: "900-43-4040")
      expect(response).to have_http_status(:gone)
      expect(response.parsed_body.fetch("code")).to eq("w4_assisted_session_idle")
      expect(EmployeeW4AssistedSession.last.end_reason).to eq("idle_timeout")

      # Hard 30-minute expiry even with activity before 15 min.
      launch_session(actor: admin, audience: :admin)
      redeem_grant(response.parsed_body.dig("data", "launch_grant"))
      hard_token = response.parsed_body.dig("data", "session_token")
      ack_session(hard_token)
      expect(response).to have_http_status(:ok)
      travel 12.minutes
      step_request(hard_token, step: "identity", w4_entries: identity_entries, ssn: "900-43-4040")
      expect(response).to have_http_status(:ok)
      travel 12.minutes
      step_request(hard_token, step: "filing", w4_entries: response.parsed_body.dig("data", "entries").merge("filing_status" => "single"))
      expect(response).to have_http_status(:ok)
      travel 7.minutes
      step_request(hard_token, step: "jobs", w4_entries: response.parsed_body.dig("data", "entries"))
      expect(response).to have_http_status(:gone)
      expect(response.parsed_body.fetch("code")).to eq("w4_assisted_session_expired")
      expect(EmployeeW4AssistedSession.last.end_reason).to eq("hard_timeout")
    end

    it "issues ID-checked masked copies for active and terminated workers and respects client W-4 PDF access policy" do
      # Create a signed assisted W-4 first.
      launch_session(actor: client_manager, audience: :client)
      redeem_grant(response.parsed_body.dig("data", "launch_grant"))
      token = response.parsed_body.dig("data", "session_token")
      review_data = complete_steps_to_sign!(token)
      post "/api/v1/assisted_w4/sessions/sign",
        params: {
          w4_entries: review_data.dig("review", "entries"),
          payload_sha256: review_data.dig("review", "payload_sha256"),
          ceremony_version_id: review_data.dig("ceremony", "id"),
          ceremony_digest: review_data.dig("ceremony", "digest"),
          typed_name: "Ana M. Danon Cruz"
        },
        headers: { "X-Assisted-W4-Session" => token },
        as: :json
      expect(response).to have_http_status(:created)
      signature = EmployeeW4Signature.where(employee: employee).last

      # Terminate the worker to verify former-worker copy issuance works.
      employee.update!(status: "terminated", termination_date: Date.new(2026, 6, 20))

      # Client manager W-4 PDF access is OFF (hr.checklists.client_view is off) -> 403 client_w4_pdf_access_disabled.
      get "/api/v1/client/employees/#{employee.id}/w4_assisted_sessions/copies", headers: auth_headers(client_manager)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.fetch("code")).to eq("client_w4_pdf_access_disabled")

      post "/api/v1/client/employees/#{employee.id}/w4_assisted_sessions/in_person_copy",
        params: { signature_id: signature.id, assisted_id_type: "guam_driver_license", id_checked_confirmed: true },
        headers: auth_headers(client_manager),
        as: :json
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.fetch("code")).to eq("client_w4_pdf_access_disabled")

      # Cornerstone staff fulfills the copy directly even while client W-4 PDF access is off and worker is terminated.
      post "/api/v1/admin/employees/#{employee.id}/w4_assisted_sessions/in_person_copy",
        params: { signature_id: signature.id, assisted_id_type: "us_passport", id_checked_confirmed: true },
        headers: auth_headers(admin),
        as: :json
      expect(response).to have_http_status(:ok)
      expect(response.content_type).to include("application/pdf")
      expect(response.headers.fetch("Cache-Control")).to include("no-store")
      pdf_text = PDF::Reader.new(StringIO.new(response.body)).pages.map(&:text).join("\n")
      expect(pdf_text).to include("***-**-4040")
      expect(pdf_text).not_to include("900-43-4040")

      audit = AuditLog.where(action: "employee_w4#in_person_copy_issued").last
      expect(audit.metadata).to include("assisted_id_type" => "us_passport", "worker_status" => "former", "issuer_role" => "cornerstone_staff")

      # Turn on client W-4 PDF access (hr.checklists + hr.checklists.client_view) -> client manager can now issue copy.
      ModuleSwitch.turn_on!(company, "hr.checklists", actor: admin, expected_id: nil, checks: {})
      ModuleSwitch.turn_on!(company, "hr.checklists.client_view", actor: admin, expected_id: nil, checks: { "staff_script" => "Passed" })

      post "/api/v1/client/employees/#{employee.id}/w4_assisted_sessions/in_person_copy",
        params: { signature_id: signature.id, assisted_id_type: "guam_id", id_checked_confirmed: true },
        headers: auth_headers(client_manager),
        as: :json
      expect(response).to have_http_status(:ok)
      expect(response.content_type).to include("application/pdf")
    end

    it "fences the facilitator's already-issued JWT immediately once grant redemption begins" do
      # Before handoff, the facilitator's JWT works on /auth/me and admin routes.
      get "/api/v1/auth/me", headers: auth_headers(admin, sid: "sess_live_mgr")
      expect(response).to have_http_status(:ok)

      launch_session(actor: admin, audience: :admin, sid: "sess_live_mgr")
      grant = response.parsed_body.dig("data", "launch_grant")

      redeem_grant(grant)
      expect(response).to have_http_status(:ok)

      # Immediately after redemption, the already-issued JWT with the bound sid is rejected by Payroll itself.
      get "/api/v1/auth/me", headers: auth_headers(admin, sid: "sess_live_mgr")
      expect(response).to have_http_status(:unauthorized)
      expect(response.parsed_body.fetch("code")).to eq("session_revoked")

      get "/api/v1/admin/employees/#{employee.id}/w4_assisted_sessions/eligibility",
        headers: auth_headers(admin, sid: "sess_live_mgr")
      expect(response).to have_http_status(:unauthorized)
      expect(response.parsed_body.fetch("code")).to eq("session_revoked")

      # Dual-role facilitator with an active employee portal link is also fenced on employee portal routes.
      company.client_operating_profiles.last.update!(
        employee_portal_enabled: true,
        options: { "subdomain_enabled" => true, "employee_portal" => { "features" => { "tax_forms" => true } } }
      )
      company.reload
      activate_employee_app!(company)
      EmployeeAppSwitch::Enforcement.reset_cache!
      admin_employee = create(:employee, company: company, first_name: "Facilitator", last_name: "Admin", ssn_encrypted: "900-43-4049")
      link = EmployeeAccountLink.create!(company: company, employee: admin_employee, user: admin, status: "active")
      allow(EmployeeAppSwitch::Enforcement).to receive(:demo_request_allowed?).and_return(true)
      allow(EmployeeAppSwitch::Enforcement).to receive(:app_open?).and_return(true)
      allow(EmployeeLinks).to receive(:demo_request_allowed?).and_return(true)
      origin = "https://assisted-w4-demo.shimizu-technology.com"

      get "/api/v1/employee/w4",
        headers: bearer(admin.clerk_id, sid: "sess_live_mgr", azp: origin, fva: [ 0, 1 ], two_factor_enabled: true)
          .merge("Origin" => origin, "X-Employee-Link-Id" => link.id.to_s)
      expect(response).to have_http_status(:unauthorized)

      get "/api/v1/employee/w4",
        headers: bearer(admin.clerk_id, sid: "sess_fresh_signin", azp: origin, fva: [ 0, 1 ], two_factor_enabled: true)
          .merge("Origin" => origin, "X-Employee-Link-Id" => link.id.to_s)
      expect(response).to have_http_status(:ok)

      # A fresh manager sign-in with a new Clerk sid works normally.
      get "/api/v1/auth/me", headers: auth_headers(admin, sid: "sess_fresh_signin")
      expect(response).to have_http_status(:ok)
    end

    it "binds sign strictly to the latest reviewed payload and invalidates review on earlier step revisit" do
      launch_session(actor: admin, audience: :admin, sid: "sess_review_bind")
      redeem_grant(response.parsed_body.dig("data", "launch_grant"))
      token = response.parsed_body.dig("data", "session_token")

      review1 = complete_steps_to_sign!(token, overrides: { adjustments: { "additional_withholding" => "15.00" } })

      # Revisit an earlier step with updated entries without re-running review -> signing with review1 is rejected.
      updated_entries = review1.dig("review", "entries").merge("additional_withholding" => "40.00")
      step_request(token, step: "adjustments", w4_entries: updated_entries)
      expect(response).to have_http_status(:ok)
      expect(EmployeeW4AssistedSession.last.reviewed_payload_sha256).to be_nil

      post "/api/v1/assisted_w4/sessions/sign",
        params: {
          w4_entries: review1.dig("review", "entries"),
          payload_sha256: review1.dig("review", "payload_sha256"),
          ceremony_version_id: review1.dig("ceremony", "id"),
          ceremony_digest: review1.dig("ceremony", "digest"),
          typed_name: "Ana M. Danon Cruz"
        },
        headers: { "X-Assisted-W4-Session" => token },
        as: :json
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body.fetch("code")).to eq("w4_unvisited_step")

      # Complete exempt and review again -> signing with the older review1 pair is still rejected, while review2 succeeds.
      step_request(token, step: "exempt", w4_entries: updated_entries)
      expect(response).to have_http_status(:ok)
      step_request(token, step: "review", w4_entries: updated_entries)
      expect(response).to have_http_status(:ok)
      review2 = response.parsed_body.fetch("data")

      post "/api/v1/assisted_w4/sessions/sign",
        params: {
          w4_entries: review1.dig("review", "entries"),
          payload_sha256: review1.dig("review", "payload_sha256"),
          ceremony_version_id: review2.dig("ceremony", "id"),
          ceremony_digest: review2.dig("ceremony", "digest"),
          typed_name: "Ana M. Danon Cruz"
        },
        headers: { "X-Assisted-W4-Session" => token },
        as: :json
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body.fetch("code")).to eq("w4_payload_changed")

      post "/api/v1/assisted_w4/sessions/sign",
        params: {
          w4_entries: review2.dig("review", "entries"),
          payload_sha256: review2.dig("review", "payload_sha256"),
          ceremony_version_id: review2.dig("ceremony", "id"),
          ceremony_digest: review2.dig("ceremony", "digest"),
          typed_name: "Ana M. Danon Cruz"
        },
        headers: { "X-Assisted-W4-Session" => token },
        as: :json
      expect(response).to have_http_status(:created), response.body
      expect(EmployeeW4Signature.where(employee: employee).last.payload.fetch("additional_withholding")).to eq("40.00")
    end

    it "excludes client-managed own-record candidates from staff launch preflight" do
      features = instance_double(CompanyFeatures, client_managed_employee_lifecycle?: true)
      allow(CompanyFeatures).to receive(:for).with(company).and_return(features)
      second_reviewer.update!(name: "#{employee.first_name} #{employee.last_name}")

      get "/api/v1/admin/employees/#{employee.id}/w4_assisted_sessions/eligibility",
        headers: auth_headers(admin)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("data", "eligible")).to be(false)
      expect(response.parsed_body.dig("data", "second_reviewer_available")).to be(false)

      launch_session(actor: admin, audience: :admin)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("code")).to eq("w4_second_reviewer_required")
    end

    it "issues ID-checked masked copies for paper-only active, historical, and terminated workers using recorded identity" do
      paper_request = EmployeeChangeRequest.create!(
        company: company,
        employee: employee,
        requested_by: admin,
        request_kind: "w4",
        status: :approved,
        proposed_changes: {
          "filing_status" => "married",
          "w4_form_version" => 2026,
          "received_on" => "2026-06-01"
        },
        original_values: {
          "paper_identity" => {
            "first_name" => "Ana",
            "middle_initial" => "M",
            "last_name" => "Prior-Maiden-Name",
            "address_line1" => "99 Old Marine Corps Dr",
            "city" => "Dededo",
            "state" => "GU",
            "zip" => "96929",
            "ssn_last4" => "4040"
          }
        }
      )
      paper_election = EmployeeW4Election.create!(
        company: company,
        employee: employee,
        employee_change_request: paper_request,
        received_on: Date.new(2026, 6, 1),
        effective_on: Date.new(2026, 6, 15),
        w4_signed_on: nil,
        filing_status: "married",
        w4_step2_multiple_jobs: false,
        w4_dependent_credit: 2000,
        additional_withholding: 30,
        w4_form_version: "2026",
        source: "paper",
        receipt_method: "paper",
        reason: "Paper Form W-4 received at onboarding"
      )
      historical_paper_election = EmployeeW4Election.create!(
        company: company,
        employee: employee,
        received_on: Date.new(2025, 3, 10),
        effective_on: Date.new(2025, 3, 16),
        w4_signed_on: nil,
        filing_status: "single",
        w4_step2_multiple_jobs: false,
        w4_dependent_credit: 0,
        additional_withholding: 10,
        w4_form_version: "2025",
        source: "paper",
        receipt_method: "paper",
        reason: "Historical 2025 paper W-4"
      )
      employee.update!(status: "terminated", termination_date: Date.new(2026, 6, 15))

      get "/api/v1/admin/employees/#{employee.id}/w4_assisted_sessions/copies", headers: auth_headers(admin)
      expect(response).to have_http_status(:ok)
      copies = response.parsed_body.dig("data", "copies")
      expect(copies.length).to eq(2)
      expect(copies.map { |c| [ c["form_year"], c["election_id"] ] }).to eq([
        [ 2026, paper_election.id ],
        [ 2025, historical_paper_election.id ]
      ])

      # Client manager W-4 PDF access policy still gates paper-only copies too.
      post "/api/v1/client/employees/#{employee.id}/w4_assisted_sessions/in_person_copy",
        params: { election_id: paper_election.id, assisted_id_type: "guam_driver_license", id_checked_confirmed: true },
        headers: auth_headers(client_manager),
        as: :json
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.fetch("code")).to eq("client_w4_pdf_access_disabled")

      # Staff issues the 2026 masked copy: preserves recorded paper_identity and does NOT print effective_on as signed date.
      post "/api/v1/admin/employees/#{employee.id}/w4_assisted_sessions/in_person_copy",
        params: { election_id: paper_election.id, assisted_id_type: "us_passport", id_checked_confirmed: true },
        headers: auth_headers(admin),
        as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(response.content_type).to include("application/pdf")
      expect(response.headers.fetch("Cache-Control")).to include("no-store")
      pdf_text = PDF::Reader.new(StringIO.new(response.body)).pages.map(&:text).join("\n")
      expect(pdf_text).to include("***-**-4040")
      expect(pdf_text).not_to include("900-43-4040")
      expect(pdf_text).to include("Paper transcription")
      expect(pdf_text).to include("Prior-Maiden-Name")
      expect(pdf_text).to include("99 Old Marine Corps Dr")
      expect(pdf_text).not_to include("06/15/2026")

      audit = AuditLog.where(action: "employee_w4#in_person_copy_issued").last
      expect(audit.metadata).to include("copy_kind" => "paper", "election_id" => paper_election.id, "worker_status" => "former")

      # Historical 2025 paper election also produces a masked summary PDF without fabricating a signature date.
      post "/api/v1/admin/employees/#{employee.id}/w4_assisted_sessions/in_person_copy",
        params: { election_id: historical_paper_election.id, assisted_id_type: "us_passport", id_checked_confirmed: true },
        headers: auth_headers(admin),
        as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(response.content_type).to include("application/pdf")
      historical_text = PDF::Reader.new(StringIO.new(response.body)).pages.map(&:text).join("\n")
      expect(historical_text).to include("Paper transcription - see the signed original")
      expect(historical_text).to include("Form W-4 (2025)")
      expect(historical_text).to include("***-**-4040")
      expect(historical_text).not_to include("900-43-4040")
      expect(historical_text).to include("Date signed (as recorded): Not recorded")
    end

    it "enforces W4LockInGuard at Review and under lock at Sign, allowing only strict withholding increases" do
      load Rails.root.join("db/seeds/tax_configs.rb")

      record_lock_in = lambda do |amount: "40.00", filing_status: "single", reference: "TEST-ASSISTED-LOCK-1"|
        activation = CompanyModuleSwitch.open.find_by!(company: company, key: W4LockInGuard::KEY)
        W4WithholdingLetterRecording.new(
          employee: employee.reload,
          actor: admin,
          attributes: {
            agency: "drt",
            letter_type: "lock_in",
            letter_date: "2026-04-01",
            received_on: "2026-05-01",
            begin_on: "2026-06-01",
            filing_status: filing_status,
            reference: reference,
            adjustments: { additional_withholding: amount }
          }
        ).call!(activation: activation)
      end

      # 1) Active lock-in letter refuses a W-4 that withholds less at Review.
      record_lock_in.call(amount: "40.00", filing_status: "single")
      launch_session(actor: admin, audience: :admin)
      redeem_grant(response.parsed_body.dig("data", "launch_grant"))
      token = response.parsed_body.dig("data", "session_token")

      step_request(token, step: "identity", w4_entries: identity_entries, ssn: "900-43-4040")
      expect(response).to have_http_status(:ok)
      %w[filing jobs credits adjustments exempt].each do |st|
        payload = response.parsed_body.dig("data", "entries").merge(
          "filing_status" => "single",
          "w4_step2_multiple_jobs" => false,
          "w4_dependent_credit" => "0",
          "additional_withholding" => "10.00",
          "withholding_exempt" => false
        )
        step_request(token, step: st, w4_entries: payload)
        expect(response).to have_http_status(:ok), "#{response.status}: #{response.body}"
      end
      step_request(token, step: "review", w4_entries: response.parsed_body.dig("data", "entries"))
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("code")).to eq(W4LockInGuard::CODE)
      expect(EmployeeW4Signature.count).to eq(0)

      # 2) Same session with strictly higher withholding succeeds at Review and Sign.
      step_request(token, step: "adjustments", w4_entries: identity_entries.merge(
        "filing_status" => "single",
        "w4_step2_multiple_jobs" => false,
        "w4_dependent_credit" => "0",
        "additional_withholding" => "90.00"
      ))
      expect(response).to have_http_status(:ok), response.body
      step_request(token, step: "exempt", w4_entries: response.parsed_body.dig("data", "entries").merge("withholding_exempt" => false))
      expect(response).to have_http_status(:ok), response.body
      step_request(token, step: "review", w4_entries: response.parsed_body.dig("data", "entries"))
      expect(response).to have_http_status(:ok), response.body
      review_data = response.parsed_body.fetch("data")

      post "/api/v1/assisted_w4/sessions/sign",
        params: {
          w4_entries: review_data.dig("review", "entries"),
          payload_sha256: review_data.dig("review", "payload_sha256"),
          ceremony_version_id: review_data.dig("ceremony", "id"),
          ceremony_digest: review_data.dig("ceremony", "digest"),
          typed_name: "Ana M. Danon Cruz"
        },
        headers: { "X-Assisted-W4-Session" => token },
        as: :json
      expect(response).to have_http_status(:created), response.body
      expect(EmployeeW4Signature.count).to eq(1)

      # 3) Lock-in letter recorded between Review and Sign is refused under lock at Sign.
      launch_session(actor: admin, audience: :admin)
      redeem_grant(response.parsed_body.dig("data", "launch_grant"))
      second_token = response.parsed_body.dig("data", "session_token")
      second_review = complete_steps_to_sign!(second_token, overrides: {
        filing: { "filing_status" => "single" },
        jobs: { "w4_step2_multiple_jobs" => false },
        credits: { "step3_children_credit" => nil, "step3_other_dependents_credit" => nil, "w4_dependent_credit" => "0" },
        adjustments: { "w4_step4a_other_income" => nil, "w4_step4b_deductions" => nil, "additional_withholding" => "90.00" }
      })
      # Modify the lock-in upward to $150 extra withholding AFTER review and BEFORE sign.
      record_lock_in.call(amount: "150.00", filing_status: "single", reference: "TEST-ASSISTED-LOCK-2")
      objects_before = objects.size

      post "/api/v1/assisted_w4/sessions/sign",
        params: {
          w4_entries: second_review.dig("review", "entries"),
          payload_sha256: second_review.dig("review", "payload_sha256"),
          ceremony_version_id: second_review.dig("ceremony", "id"),
          ceremony_digest: second_review.dig("ceremony", "digest"),
          typed_name: "Ana M. Danon Cruz"
        },
        headers: { "X-Assisted-W4-Session" => second_token },
        as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("code")).to eq(W4LockInGuard::CODE)
      expect(EmployeeW4Signature.count).to eq(1)
      expect(objects.size).to eq(objects_before)
    end

    it "rejects non-affirmative confirmation strings like 'no' on launch and in-person copy issuance" do
      paper_election = EmployeeW4Election.create!(
        company: company,
        employee: employee,
        received_on: Date.new(2026, 6, 10),
        effective_on: Date.new(2026, 6, 15),
        w4_signed_on: Date.new(2026, 6, 9),
        filing_status: "single",
        w4_step2_multiple_jobs: false,
        w4_dependent_credit: 0,
        additional_withholding: 0,
        w4_form_version: "2026",
        source: "paper",
        receipt_method: "paper",
        reason: "Synthetic paper W-4 for confirmation check"
      )

      [ "no", "false", "0", false, "", "yes" ].each do |bad_value|
        launch_session(actor: admin, audience: :admin, attestation: bad_value)
        expect(response).to have_http_status(:unprocessable_content), "Expected 422 for launch attestation=#{bad_value.inspect}, got #{response.status}"
        expect(response.parsed_body.fetch("code")).to eq("w4_attestation_required")
      end
      expect(EmployeeW4AssistedSession.count).to eq(0)

      [ "no", "false", "0", false, "", "yes" ].each do |bad_value|
        post "/api/v1/admin/employees/#{employee.id}/w4_assisted_sessions/in_person_copy",
          params: { election_id: paper_election.id, assisted_id_type: "guam_driver_license", id_checked_confirmed: bad_value },
          headers: auth_headers(admin),
          as: :json
        expect(response).to have_http_status(:unprocessable_content), "Expected 422 for copy confirmation=#{bad_value.inspect}, got #{response.status}"
        expect(response.parsed_body.fetch("code")).to eq("w4_attestation_required")
      end
      expect(AuditLog.where(action: "employee_w4#in_person_copy_issued").count).to eq(0)
    end

    it "revalidates revoked client manager access under lock on launch and in-person copy even when accessible_company_ids was memoized" do
      ModuleSwitch.turn_on!(company, "hr.checklists", actor: admin, expected_id: nil, checks: {})
      ModuleSwitch.turn_on!(company, "hr.checklists.client_view", actor: admin, expected_id: nil, checks: { "staff_script" => "Passed" })
      paper_election = EmployeeW4Election.create!(
        company: company,
        employee: employee,
        received_on: Date.new(2026, 6, 10),
        effective_on: Date.new(2026, 6, 15),
        w4_signed_on: Date.new(2026, 6, 9),
        filing_status: "single",
        w4_step2_multiple_jobs: false,
        w4_dependent_credit: 0,
        additional_withholding: 0,
        w4_form_version: "2026",
        source: "paper",
        receipt_method: "paper",
        reason: "Synthetic paper W-4 for revocation test"
      )

      # Populate the memoized accessible_company_ids on the User instance, then revoke the assignment.
      expect(client_manager.can_access_company?(company.id)).to be(true)
      CompanyAssignment.where(user_id: client_manager.id, company_id: company.id).delete_all
      expect(client_manager.can_access_company?(company.id)).to be(true) # stale memo

      expect {
        W4AssistedSigning.launch!(
          company: company,
          employee: employee,
          actor: client_manager,
          claims: fresh_claims(client_manager).merge("sid" => "sess_revoked_mgr"),
          form_year: 2026,
          assisted_id_type: "guam_driver_license",
          attestation_confirmed: true,
          ip_address: "127.0.0.1",
          user_agent: "RSpec"
        )
      }.to raise_error(W4AssistedSigning::AccessDenied)
      expect(EmployeeW4AssistedSession.count).to eq(0)

      expect {
        W4AssistedSigning.issue_in_person_copy!(
          company: company,
          employee: employee,
          actor: client_manager,
          election_id: paper_election.id,
          assisted_id_type: "guam_driver_license",
          id_checked_confirmed: true
        )
      }.to raise_error(W4AssistedSigning::AccessDenied)
      expect(AuditLog.where(action: "employee_w4#in_person_copy_issued").count).to eq(0)

      # Also verify HTTP controller path rejects a revocation occurring after pre-check, inside the transaction.
      CompanyAssignment.create!(user: client_manager, company: company)
      allow(W4AssistedSigning).to receive(:launch!).and_wrap_original do |orig, **kwargs|
        CompanyAssignment.where(user_id: client_manager.id, company_id: company.id).delete_all
        orig.call(**kwargs)
      end
      launch_session(actor: client_manager, audience: :client)
      expect(response).to have_http_status(:forbidden)
      expect(EmployeeW4AssistedSession.count).to eq(0)

      CompanyAssignment.create!(user: client_manager, company: company)
      allow(W4AssistedSigning).to receive(:issue_in_person_copy!).and_wrap_original do |orig, **kwargs|
        CompanyAssignment.where(user_id: client_manager.id, company_id: company.id).delete_all
        orig.call(**kwargs)
      end
      post "/api/v1/client/employees/#{employee.id}/w4_assisted_sessions/in_person_copy",
        params: { election_id: paper_election.id, assisted_id_type: "guam_driver_license", id_checked_confirmed: true },
        headers: auth_headers(client_manager),
        as: :json
      expect(response).to have_http_status(:forbidden)
      expect(AuditLog.where(action: "employee_w4#in_person_copy_issued").count).to eq(0)
    end

    it "requires both handoff parts and clears the host-only cookie on redemption" do
      launch_session(actor: admin, audience: :admin)
      grant = response.parsed_body.dig("data", "launch_grant")
      cookie = response.headers.fetch("Set-Cookie")
      expect(cookie).to start_with("__Secure-cp-assisted-w4-")
      expect(cookie).to include("path=/api/v1/assisted_w4/sessions/redeem", "max-age=120", "secure", "httponly", "samesite=strict")
      expect(cookie).not_to match(/;\s*domain=/i)
      expect(cookie).not_to include(grant)
      cookie_pair = cookie.split(";").first
      session = EmployeeW4AssistedSession.last

      # A different browser has the URL fragment and no host-only cookie.
      other_browser = open_session
      other_browser.https!
      other_browser.post "/api/v1/assisted_w4/sessions/redeem",
        headers: { "X-Assisted-W4-Grant" => grant }, as: :json
      expect(other_browser.response).to have_http_status(:unauthorized)

      # An interrupted navigation leaves the browser cookie alone.
      post "/api/v1/assisted_w4/sessions/redeem", as: :json
      expect(response).to have_http_status(:unauthorized)
      redeem_grant(SecureRandom.urlsafe_base64(32), cookie: cookie_pair)
      expect(response).to have_http_status(:unauthorized)
      expect(session.reload.redemption_attempted_at).to be_nil

      redeem_grant(grant)
      expect(response).to have_http_status(:ok)
      expect(response.headers.fetch("Set-Cookie")).to include(
        "#{cookie_pair.split('=').first}=;", "path=/api/v1/assisted_w4/sessions/redeem", "max-age=0"
      )
      redeem_grant(grant)
      expect(response).to have_http_status(:unauthorized)
    end

    it "rechecks worker eligibility at redemption and ends the handoff without prefill when ineligible" do
      launch_session(actor: admin, audience: :admin)
      ineligible_grant = response.parsed_body.dig("data", "launch_grant")
      employee.update!(status: "terminated", termination_date: Date.new(2026, 6, 19))

      expect(PayrollAccess::SessionRevoker).to receive(:disconnect_user).with(admin).once
      redeem_grant(ineligible_grant)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body.fetch("code")).to eq("w4_employee_ineligible")
      expect(response.parsed_body).not_to have_key("data")
      expect(EmployeeW4AssistedSession.last.status).to eq("cancelled")
    end

    it "clears the redemption cookie on abort even though its path excludes the abort request" do
      launch_session(actor: admin, audience: :admin)
      grant = response.parsed_body.dig("data", "launch_grant")
      cookie_name = response.headers.fetch("Set-Cookie").split("=").first

      post "/api/v1/assisted_w4/sessions/abort",
        params: { reason: "signout_failed" },
        headers: { "X-Assisted-W4-Grant" => grant }, as: :json
      expect(request.cookies).not_to have_key(cookie_name)
      expect(response).to have_http_status(:no_content)
      expect(response.headers.fetch("Set-Cookie")).to include(
        "#{cookie_name}=;", "path=/api/v1/assisted_w4/sessions/redeem", "max-age=0"
      )
      expect(EmployeeW4AssistedSession.last.status).to eq("cancelled")
    end

    it "disconnects facilitator sockets when the grant expires after Clerk confirms sign-out" do
      launch_session(actor: admin, audience: :admin)
      expiring_grant = response.parsed_body.dig("data", "launch_grant")
      allow(clerk_client).to receive(:revoke_and_confirm_session) do
        travel 3.minutes
        { confirmed: true, status: "revoked" }
      end
      expect(PayrollAccess::SessionRevoker).to receive(:disconnect_user).with(admin).once
      redeem_grant(expiring_grant)
      expect(response).to have_http_status(:gone)
      expect(response.parsed_body.fetch("code")).to eq("w4_assisted_grant_expired")
      expect(EmployeeW4AssistedSession.last.status).to eq("expired")
    end

    it "rechecks worker eligibility under lock at sign and refuses writing a signature if ineligible" do
      launch_session(actor: admin, audience: :admin)
      redeem_grant(response.parsed_body.dig("data", "launch_grant"))
      sign_token = response.parsed_body.dig("data", "session_token")
      review_data = complete_steps_to_sign!(sign_token)

      # Deactivate right after PDF upload so the check inside the locked W4ReviewSubmission.signed! block is exercised.
      allow(storage).to receive(:upload_immutable_private) do |key, bytes, **|
        objects[key] = bytes
        Employee.where(id: employee.id).update_all(status: "terminated", termination_date: Date.new(2026, 6, 19))
        key
      end

      post "/api/v1/assisted_w4/sessions/sign",
        params: {
          w4_entries: review_data.dig("review", "entries"),
          payload_sha256: review_data.dig("review", "payload_sha256"),
          ceremony_version_id: review_data.dig("ceremony", "id"),
          ceremony_digest: review_data.dig("ceremony", "digest"),
          typed_name: "Ana M. Danon Cruz"
        },
        headers: { "X-Assisted-W4-Session" => sign_token },
        as: :json
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body.fetch("code")).to eq("w4_employee_ineligible")
      expect(EmployeeW4Signature.count).to eq(0)
      expect(EmployeeW4AssistedSession.last.status).to eq("active")
      expect(objects).to be_empty
    end

    it "prevents an active session from surviving when a grant cancel races with redemption during or right after Phase B" do
      # Case 1: abort arrives during Phase B (while Clerk revocation read-back is pending).
      launch_session(actor: admin, audience: :admin, sid: "sess_abort_phase_b")
      grant1 = response.parsed_body.dig("data", "launch_grant")
      session1 = EmployeeW4AssistedSession.last

      allow(clerk_client).to receive(:revoke_and_confirm_session) do
        W4AssistedSigning.abort_grant!(session_id: session1.id, company_id: company.id, reason: "cancelled")
        { confirmed: true, status: "revoked" }
      end

      redeem_grant(grant1)
      expect(response).to have_http_status(:gone)
      expect(response.parsed_body.fetch("code")).to eq("w4_assisted_grant_invalid")
      expect(session1.reload.status).to eq("cancelled")
      expect(session1.end_reason).to eq("cancelled")
      expect(session1.session_token_digest).to be_nil

      # Case 2: abort arrives immediately AFTER Phase C activated the session (before browser acknowledged rotated token).
      allow(clerk_client).to receive(:revoke_and_confirm_session).and_return({ confirmed: true, status: "revoked" })
      launch_session(actor: admin, audience: :admin, sid: "sess_abort_post_phase_c")
      grant2 = response.parsed_body.dig("data", "launch_grant")
      session2 = EmployeeW4AssistedSession.last

      redeem_grant(grant2)
      expect(response).to have_http_status(:ok)
      rotated_token = response.parsed_body.dig("data", "session_token")
      expect(session2.reload.status).to eq("active")

      post "/api/v1/assisted_w4/sessions/abort",
        params: { reason: "cancelled" },
        headers: { "X-Assisted-W4-Grant" => grant2 },
        as: :json
      expect(response).to have_http_status(:no_content)
      expect(session2.reload.status).to eq("cancelled")
      expect(session2.end_reason).to eq("cancelled")

      # The rotated token minted before the late abort can no longer be used.
      step_request(rotated_token, step: "identity", w4_entries: identity_entries, ssn: "900-43-4040")
      expect(response).to have_http_status(:gone)
      expect(response.parsed_body.fetch("code")).to eq("w4_assisted_session_invalid")
    end

    it "expires an unacknowledged activation after ACK_TTL across every session-token path and preserves acknowledged sessions" do
      # Each session-token endpoint (ack, step, sign, cancel) expires an unacknowledged activation past ACK_TTL.
      %i[ack step sign cancel].each_with_index do |endpoint, idx|
        launch_session(actor: admin, audience: :admin, sid: "sess_unacked_#{idx}")
        grant = response.parsed_body.dig("data", "launch_grant")
        redeem_grant(grant)
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.dig("data", "ack_expires_at")).to be_present
        token = response.parsed_body.dig("data", "session_token")
        session = EmployeeW4AssistedSession.last
        expect(session.acknowledged_at).to be_nil

        travel EmployeeW4AssistedSession::ACK_TTL + 1.second
        case endpoint
        when :ack
          ack_session(token)
        when :step
          step_request(token, step: "identity", w4_entries: identity_entries, ssn: "900-43-4040")
        when :sign
          post "/api/v1/assisted_w4/sessions/sign",
            params: {
              w4_entries: identity_entries,
              payload_sha256: "a" * 64,
              ceremony_version_id: "1",
              ceremony_digest: "b" * 64,
              typed_name: "Ana M. Danon Cruz"
            },
            headers: { "X-Assisted-W4-Session" => token },
            as: :json
        when :cancel
          post "/api/v1/assisted_w4/sessions/cancel",
            headers: { "X-Assisted-W4-Session" => token },
            as: :json
        end

        expect(response).to have_http_status(:gone), "Expected 410 on #{endpoint}, got #{response.status}: #{response.body}"
        expect(response.parsed_body.fetch("code")).to eq("w4_assisted_session_unacknowledged")
        expect(session.reload).to have_attributes(status: "expired", end_reason: "handoff_unacknowledged")
        expect(session.revoked_at).to be_present
        expect(session.ended_at).to be_present
      end

      # An acknowledged activation survives past ACK_TTL (within IDLE_TTL) and ignores late launch-grant aborts.
      launch_session(actor: admin, audience: :admin, sid: "sess_acked_ok")
      acked_grant = response.parsed_body.dig("data", "launch_grant")
      redeem_grant(acked_grant)
      acked_token = response.parsed_body.dig("data", "session_token")
      acked_session = EmployeeW4AssistedSession.last

      ack_session(acked_token)
      expect(response).to have_http_status(:ok)
      expect(acked_session.reload.acknowledged_at).to be_present

      # A late abort using the old launch grant cannot cancel an already-acknowledged session.
      post "/api/v1/assisted_w4/sessions/abort",
        params: { reason: "cancelled" },
        headers: { "X-Assisted-W4-Grant" => acked_grant },
        as: :json
      expect(response).to have_http_status(:no_content)
      expect(acked_session.reload.status).to eq("active")

      travel EmployeeW4AssistedSession::ACK_TTL + 3.minutes
      step_request(acked_token, step: "identity", w4_entries: identity_entries, ssn: "900-43-4040")
      expect(response).to have_http_status(:ok)
    end

    it "re-enforces hr.w4_assisted_signing under lock after PDF generation during in-person copy issuance" do
      paper_election = EmployeeW4Election.create!(
        company: company,
        employee: employee,
        received_on: Date.new(2026, 6, 10),
        effective_on: Date.new(2026, 6, 15),
        w4_signed_on: Date.new(2026, 6, 9),
        filing_status: "single",
        w4_step2_multiple_jobs: false,
        w4_dependent_credit: 0,
        additional_withholding: 0,
        w4_form_version: "2026",
        source: "paper",
        receipt_method: "paper",
        reason: "Paper W-4 for switch-off race test"
      )

      assisted_switch = CompanyModuleSwitch.open.find_by!(company: company, key: "hr.w4_assisted_signing")
      allow(W4OfficialPdf).to receive(:new).and_wrap_original do |orig, **kwargs|
        pdf = orig.call(**kwargs)
        ModuleSwitch.turn_off!(company, "hr.w4_assisted_signing", actor: admin, expected_id: assisted_switch.id,
          reason: "Turned off during PDF generation")
        pdf
      end

      post "/api/v1/admin/employees/#{employee.id}/w4_assisted_sessions/in_person_copy",
        params: { election_id: paper_election.id, assisted_id_type: "us_passport", id_checked_confirmed: true },
        headers: auth_headers(admin),
        as: :json
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body.fetch("code")).to eq("module_switched_off")
      expect(AuditLog.where(action: "employee_w4#in_person_copy_issued")).to be_empty
    end

    it "rejects replayed terminal grant and session tokens with 410 without entering a promoted tenant's module gate" do
      raw_grant = SecureRandom.urlsafe_base64(32)
      raw_token = SecureRandom.urlsafe_base64(32)
      grant_digest = EmployeeW4AssistedSession.digest_token(raw_grant)
      token_digest = EmployeeW4AssistedSession.digest_token(raw_token)
      live_company = create(:company, organization: company.organization, name: "Synthetic Promoted Live")
      live_employee = create(:employee, company: live_company, first_name: "Ana", last_name: "Cruz")
      now = Time.current

      [ [ company, employee ], [ live_company, live_employee ] ].each do |target_company, target_employee|
        EmployeeW4AssistedSession.create!(
          company: target_company,
          employee: target_employee,
          form_kind: "w4",
          form_year: 2026,
          assisted_by_user: admin,
          assisted_by_role: "cornerstone_staff",
          launch_grant_digest: grant_digest,
          launch_grant_expires_at: now - 10.minutes,
          redemption_attempted_at: now - 11.minutes,
          launch_grant_redeemed_at: now - 11.minutes,
          session_token_digest: token_digest,
          assisted_id_type: "guam_driver_license",
          assisted_id_attested_at: now - 12.minutes,
          manager_step_up_at: now - 13.minutes,
          manager_auth_level: "second_factor",
          manager_session_ref_sha256: Digest::SHA256.hexdigest("sess_dup_term"),
          device_ip_address: "192.0.2.70",
          device_user_agent: "Synthetic Browser",
          status: "completed",
          started_at: now - 12.minutes,
          handoff_locked_at: now - 11.minutes,
          acknowledged_at: now - 11.minutes + 5.seconds,
          last_activity_at: now - 10.minutes,
          idle_expires_at: now + 5.minutes,
          expires_at: now + 18.minutes,
          revoked_at: now - 10.minutes,
          ended_at: now - 10.minutes,
          end_reason: "signed",
          visited_steps: { "review" => (now - 10.minutes).iso8601 },
          reviewed_payload_sha256: Digest::SHA256.hexdigest("synthetic-dup-payload")
        )
      end

      cookie_response = ActionDispatch::TestResponse.new
      AssistedW4Handoff.issue_cookie(cookie_response, raw_grant)
      handoff_cookie = Array(cookie_response.headers["Set-Cookie"]).first.split(";").first
      redeem_grant(raw_grant, cookie: handoff_cookie)
      expect(response).to have_http_status(:gone)
      expect(response.parsed_body.fetch("code")).to eq("w4_assisted_grant_invalid")

      post "/api/v1/assisted_w4/sessions/abort",
        params: { reason: "cancelled" },
        headers: { "X-Assisted-W4-Grant" => raw_grant },
        as: :json
      expect(response).to have_http_status(:no_content)

      ack_session(raw_token)
      expect(response).to have_http_status(:gone)
      expect(response.parsed_body.fetch("code")).to eq("w4_assisted_session_invalid")

      post "/api/v1/assisted_w4/sessions/cancel",
        headers: { "X-Assisted-W4-Session" => raw_token },
        as: :json
      expect(response).to have_http_status(:no_content)
    end
  end
end
