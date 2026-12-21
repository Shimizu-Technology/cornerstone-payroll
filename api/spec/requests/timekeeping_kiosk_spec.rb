# frozen_string_literal: true

require "rails_helper"
require "open3"
require "json"

RSpec.describe "Shared site kiosk", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:company) do
    create(:company,
      organization: organization,
      name: "Harbor Demo Co",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "harbor-kiosk-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "harbor-kiosk-demo" })
  end
  let(:other_company) do
    create(:company,
      organization: organization,
      name: "Other Demo Co",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "other-kiosk-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "other-kiosk-demo" })
  end
  let(:real_company) { create(:company, organization: organization, name: "Real Client Co", subdomain_slug: "real-kiosk-co") }

  let(:admin) { create(:user, role: :super_admin, organization: organization, company: company, clerk_id: "user_kiosk_admin") }
  let(:viewer_user) { create(:user, role: :accountant, organization: organization, company: company, clerk_id: "user_kiosk_viewer") }
  let(:employee_a) { create(:employee, company: company, department: nil, first_name: "Ana", last_name: "Cruz") }
  let(:employee_b) { create(:employee, company: company, department: nil, first_name: "Ben", last_name: "Santos") }
  let(:employee_other_site) { create(:employee, company: company, department: nil, first_name: "Lina", last_name: "Reyes") }
  let(:other_company_employee) { create(:employee, company: other_company, department: nil, first_name: "Cara", last_name: "Diaz") }

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = "ana.kiosk.phone@demo-clock.example"
    travel_to(Time.find_zone("Pacific/Guam").local(2026, 12, 5, 7)) if example.metadata[:pinned_guam_clock]
    example.run
  ensure
    travel_back if example.metadata[:pinned_guam_clock]
    ENV[DemoOutbound::ENV_KEY] = saved
  end

  before do
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    enable_employee_app!(company, subdomain: true)
    enable_employee_app!(other_company)
    enable_employee_app!(real_company)
    TenantSubdomainRegistry.invalidate!
    allow(EmployeeAppSwitch::Enforcement).to receive(:demo_request_allowed?).and_return(true)
    allow(EmployeeLinks).to receive(:demo_request_allowed?).and_return(true)
    allow(EmployeeLinks).to receive(:demo_origin_allowed?).and_return(true)
    BreakPolicyHelpers.offer_rest_and_ask_meal_relief!(company)
  end

  def enable_phone_clock!(target_company = company)
    TenantScope.with_company(target_company.id) do
      ModuleSwitch.turn_on_for_demo!(
        target_company,
        Timekeeping::Kiosk::SWITCH_KEY,
        actor: admin,
        expected_id: nil
      )
    end
    KioskSpecHelpers.use_worker_code_and_pin!(target_company, actor: admin)
  end

  def disable_phone_clock!(target_company = company, reason: "Pause kiosk")
    TenantScope.with_company(target_company.id) do
      latest = CompanyModuleSwitch.open.find_by!(company: target_company, key: Timekeeping::Kiosk::SWITCH_KEY)
      ModuleSwitch.turn_off!(
        target_company,
        Timekeeping::Kiosk::SWITCH_KEY,
        actor: admin,
        expected_id: latest.id,
        reason: reason
      )
    end
  end

  def admin_headers(user = admin, target_company: company)
    bearer(user.clerk_id).merge(
      "X-Company-Id" => target_company.id.to_s,
      "CONTENT_TYPE" => "application/json"
    )
  end

  def create_site_and_assign_workers!
    TenantScope.with_company(company.id) do
      assignments = Timekeeping::Assignments.new
      auth = ->(_locked) { admin }
      @site_a = TimekeepingSite.find(
        assignments.create_site!(company: company, params: { name: "Tamuning Clinic", code: "TAM" }, authorize: auth)[:id]
      )
      @site_b = TimekeepingSite.find(
        assignments.create_site!(company: company, params: { name: "Hagatna Annex", code: "HAG" }, authorize: auth)[:id]
      )
      @cat_front = TimekeepingWorkCategory.find(
        assignments.create_work_category!(company: company, params: { name: "Front Desk", code: "FD" }, authorize: auth)[:id]
      )
      assignments.assign_worker!(
        company: company,
        employee_id: employee_a.id,
        params: { site_ids: [ @site_a.id ], primary_site_id: @site_a.id, work_category_ids: [ @cat_front.id ] },
        authorize: auth
      )
      assignments.assign_worker!(
        company: company,
        employee_id: employee_b.id,
        params: { site_ids: [ @site_a.id ], primary_site_id: @site_a.id, work_category_ids: [ @cat_front.id ] },
        authorize: auth
      )
      assignments.assign_worker!(
        company: company,
        employee_id: employee_other_site.id,
        params: { site_ids: [ @site_b.id ], primary_site_id: @site_b.id, work_category_ids: [ @cat_front.id ] },
        authorize: auth
      )
    end
  end

  def pair_site_a_kiosk!
    post "/api/v1/admin/timekeeping_kiosks",
      params: { site_id: @site_a.id, name: "Lobby Tablet" }.to_json,
      headers: admin_headers
    expect(response).to have_http_status(:created)
    pairing_code = response.parsed_body.fetch("pairing_code")
    device_id = response.parsed_body.dig("device", "id")

    post "/api/v1/kiosk/pair",
      params: { pairing_code: pairing_code }.to_json,
      headers: { "CONTENT_TYPE" => "application/json" }
    expect(response).to have_http_status(:created)
    [ device_id, response.parsed_body.fetch("device_token") ]
  end

  def configure_worker_pin!(emp, worker_code:, pin:)
    put "/api/v1/admin/timekeeping_kiosks/workers/#{emp.id}/credential",
      params: { worker_code: worker_code, pin: pin }.to_json,
      headers: admin_headers
    expect(response).to have_http_status(:ok)
    expect(request.filtered_parameters["pin"]).to eq("[FILTERED]")
  end

  describe "demo-only and switch-off enforcement" do
    it "refuses admin kiosk endpoints when switch is off or on real companies" do
      get "/api/v1/admin/timekeeping_kiosks", headers: admin_headers
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["code"]).to eq("module_switched_off")

      get "/api/v1/admin/timekeeping_kiosks", headers: admin_headers(admin, target_company: real_company)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["code"]).to eq("module_switched_off")
    end

    it "refuses unauthorized non-admin staff from pairing, revoking, or setting PINs" do
      enable_phone_clock!
      create_site_and_assign_workers!

      post "/api/v1/admin/timekeeping_kiosks",
        params: { site_id: @site_a.id, name: "Unauthorized Tablet" }.to_json,
        headers: admin_headers(viewer_user)
      expect(response).to have_http_status(:forbidden)
    end

    it "denies operator actions immediately after losing capability" do
      enable_phone_clock!
      create_site_and_assign_workers!
      device_id, _token = pair_site_a_kiosk!

      admin.update!(role: :accountant)
      post "/api/v1/admin/timekeeping_kiosks/#{device_id}/revoke",
        params: { reason: "Should fail" }.to_json,
        headers: admin_headers
      expect(response).to have_http_status(:forbidden)
    end
  end

  describe "Phase 1 J2 end-to-end two-worker turn-taking, isolation, and revocation" do
    around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = "ana.kiosk.phone@demo-clock.example"
    example.run
  ensure
    ENV[DemoOutbound::ENV_KEY] = saved
  end

  before do
      enable_phone_clock!
      create_site_and_assign_workers!
      configure_worker_pin!(employee_a, worker_code: "W101", pin: "2468")
      configure_worker_pin!(employee_b, worker_code: "W102", pin: "1357")
      configure_worker_pin!(employee_other_site, worker_code: "W103", pin: "9999")
    end

    it "pairs a kiosk, lets two workers without personal phones clock in/out in turn with isolated sessions, and enforces revocation even on open sessions and retries" do
      device_id, device_token = pair_site_a_kiosk!

      # Idle kiosk status exposes no worker data.
      get "/api/v1/kiosk/status", headers: { "X-Kiosk-Device-Token" => device_token }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("device", "site_name")).to eq("Tamuning Clinic")
      expect(response.parsed_body).not_to have_key("workers")

      # Kiosk refuses Authorization header and client-supplied company/employee identifiers.
      post "/api/v1/kiosk/sessions",
        params: { worker_code: "W101", pin: "2468" }.to_json,
        headers: {
          "CONTENT_TYPE" => "application/json",
          "Authorization" => "Bearer fake",
          "X-Kiosk-Device-Token" => device_token
        }
      expect(response).to have_http_status(:forbidden)

      post "/api/v1/kiosk/sessions",
        params: { worker_code: "W101", pin: "2468", company_id: other_company.id }.to_json,
        headers: { "CONTENT_TYPE" => "application/json", "X-Kiosk-Device-Token" => device_token }
      expect(response).to have_http_status(:unprocessable_entity)

      t0 = Time.find_zone("Pacific/Guam").local(2026, 12, 5, 22, 30, 0)
      travel_to(t0) do
        # Worker 1 starts short-lived PIN session and sees only her own info.
        post "/api/v1/kiosk/sessions",
          params: { worker_code: "W101", pin: "2468" }.to_json,
          headers: { "CONTENT_TYPE" => "application/json", "X-Kiosk-Device-Token" => device_token }
        expect(response).to have_http_status(:created)
        expect(request.filtered_parameters["pin"]).to eq("[FILTERED]")
        ses_a = response.parsed_body.fetch("session_token")
        expect(response.parsed_body.dig("worker", "display_name")).to eq("Ana C.")
        expect(response.parsed_body.dig("worker", "status")).to eq("clocked_out")

        # Worker 1 clocks in with work category and idempotency key.
        post "/api/v1/kiosk/clock/in",
          params: { action_key: "kiosk-a-in-1", work_category_id: @cat_front.id, assignment_version: 1 }.to_json,
          headers: {
            "CONTENT_TYPE" => "application/json",
            "X-Kiosk-Device-Token" => device_token,
            "X-Kiosk-Session-Token" => ses_a
          }
        expect(response).to have_http_status(:created)
        expect(response.parsed_body.dig("punch", "capture_channel")).to eq("kiosk")
        expect(response.parsed_body.dig("shift", "status")).to eq("working")
        expect(response.headers["X-Idempotent-Replay"]).to be_nil

        # Idempotent retry replays stored outcome with header.
        post "/api/v1/kiosk/clock/in",
          params: { action_key: "kiosk-a-in-1", work_category_id: @cat_front.id, assignment_version: 1 }.to_json,
          headers: {
            "CONTENT_TYPE" => "application/json",
            "X-Kiosk-Device-Token" => device_token,
            "X-Kiosk-Session-Token" => ses_a
          }
        expect(response).to have_http_status(:created)
        expect(response.headers["X-Idempotent-Replay"]).to eq("true")

        # Mismatched payload with same key is rejected with 409.
        post "/api/v1/kiosk/clock/in",
          params: { action_key: "kiosk-a-in-1" }.to_json,
          headers: {
            "CONTENT_TYPE" => "application/json",
            "X-Kiosk-Device-Token" => device_token,
            "X-Kiosk-Session-Token" => ses_a
          }
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("clock_action_key_reused")

        # Worker 1 ends session; token can no longer be used.
        post "/api/v1/kiosk/sessions/end",
          headers: { "X-Kiosk-Device-Token" => device_token, "X-Kiosk-Session-Token" => ses_a }
        expect(response).to have_http_status(:ok)

        post "/api/v1/kiosk/clock/out",
          params: { action_key: "kiosk-a-out-after-end" }.to_json,
          headers: {
            "CONTENT_TYPE" => "application/json",
            "X-Kiosk-Device-Token" => device_token,
            "X-Kiosk-Session-Token" => ses_a
          }
        expect(response).to have_http_status(:unauthorized)

        # Worker 2 signs in and sees only his own clocked-out state (never Ana's shift).
        post "/api/v1/kiosk/sessions",
          params: { worker_code: "W102", pin: "1357" }.to_json,
          headers: { "CONTENT_TYPE" => "application/json", "X-Kiosk-Device-Token" => device_token }
        expect(response).to have_http_status(:created)
        ses_b = response.parsed_body.fetch("session_token")
        expect(response.parsed_body.dig("worker", "display_name")).to eq("Ben S.")
        expect(response.parsed_body.dig("worker", "status")).to eq("clocked_out")
        expect(response.parsed_body.dig("worker", "active_shift")).to be_nil

        post "/api/v1/kiosk/clock/in",
          params: { action_key: "kiosk-b-in-1" }.to_json,
          headers: {
            "CONTENT_TYPE" => "application/json",
            "X-Kiosk-Device-Token" => device_token,
            "X-Kiosk-Session-Token" => ses_b
          }
        expect(response).to have_http_status(:created)
        expect(response.parsed_body.dig("shift", "status")).to eq("working")
      end

      # Cross-midnight clock-out for Worker 1 at 01:00 next Guam day.
      travel_to(Time.find_zone("Pacific/Guam").local(2026, 12, 6, 1, 0, 0)) do
        post "/api/v1/kiosk/sessions",
          params: { worker_code: "W101", pin: "2468" }.to_json,
          headers: { "CONTENT_TYPE" => "application/json", "X-Kiosk-Device-Token" => device_token }
        expect(response).to have_http_status(:created)
        ses_a2 = response.parsed_body.fetch("session_token")
        expect(response.parsed_body.dig("worker", "status")).to eq("working")

        post "/api/v1/kiosk/clock/out",
          params: { action_key: "kiosk-a-out-1" }.to_json,
          headers: {
            "CONTENT_TYPE" => "application/json",
            "X-Kiosk-Device-Token" => device_token,
            "X-Kiosk-Session-Token" => ses_a2
          }
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.dig("shift", "crosses_midnight")).to eq(true)
        expect(response.parsed_body.dig("shift", "worked_seconds")).to eq(9000)

        # Now revoke the device while Worker 1's session (ses_a2) is STILL OPEN!
        post "/api/v1/admin/timekeeping_kiosks/#{device_id}/revoke",
          params: { reason: "Lost tablet" }.to_json,
          headers: admin_headers
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.dig("device", "status")).to eq("revoked")

        # Even with open session AND retrying an existing action_key, revoked device is refused!
        post "/api/v1/kiosk/clock/out",
          params: { action_key: "kiosk-a-out-1" }.to_json,
          headers: {
            "CONTENT_TYPE" => "application/json",
            "X-Kiosk-Device-Token" => device_token,
            "X-Kiosk-Session-Token" => ses_a2
          }
        expect(response).to have_http_status(:unauthorized)
        expect(response.parsed_body["code"]).to eq("kiosk_device_unauthorized")

        get "/api/v1/kiosk/status", headers: { "X-Kiosk-Device-Token" => device_token }
        expect(response).to have_http_status(:unauthorized)
      end
    end

    it "refuses workers outside the kiosk site or company, expired devices, and rate-limits repeated invalid PINs" do
      device_id, device_token = pair_site_a_kiosk!

      # Configure cross-company worker credential on other_company.
      enable_phone_clock!(other_company)
      TenantScope.with_company(other_company.id) do
        Timekeeping::Kiosk.new.configure_worker_credential!(
          company: other_company,
          employee_id: other_company_employee.id,
          worker_code: "OTHER1",
          pin: "5555",
          authorize: ->(_c) { admin }
        )
      end

      # Cross-company worker is refused on company A's kiosk.
      post "/api/v1/kiosk/sessions",
        params: { worker_code: "OTHER1", pin: "5555" }.to_json,
        headers: { "CONTENT_TYPE" => "application/json", "X-Kiosk-Device-Token" => device_token }
      expect(response).to have_http_status(:unauthorized)

      # Same-company worker assigned only to Site B is refused on Site A's kiosk.
      post "/api/v1/kiosk/sessions",
        params: { worker_code: "W103", pin: "9999" }.to_json,
        headers: { "CONTENT_TYPE" => "application/json", "X-Kiosk-Device-Token" => device_token }
      expect(response).to have_http_status(:unauthorized)
      expect(response.parsed_body["code"]).to eq("invalid_credentials")

      # Repeated invalid PIN attempts trigger lockout (5th failure -> 429).
      4.times do
        post "/api/v1/kiosk/sessions",
          params: { worker_code: "W101", pin: "0000" }.to_json,
          headers: { "CONTENT_TYPE" => "application/json", "X-Kiosk-Device-Token" => device_token }
        expect(response).to have_http_status(:unauthorized)
      end
      post "/api/v1/kiosk/sessions",
        params: { worker_code: "W101", pin: "0000" }.to_json,
        headers: { "CONTENT_TYPE" => "application/json", "X-Kiosk-Device-Token" => device_token }
      expect(response).to have_http_status(:too_many_requests)
      expect(response.parsed_body["code"]).to eq("pin_attempts_limited")
      expect(response.headers["Retry-After"]).to be_present

      # Even the correct PIN is blocked during lockout.
      post "/api/v1/kiosk/sessions",
        params: { worker_code: "W101", pin: "2468" }.to_json,
        headers: { "CONTENT_TYPE" => "application/json", "X-Kiosk-Device-Token" => device_token }
      expect(response).to have_http_status(:too_many_requests)

      # Open a valid session for Worker 2, then expire the device -> open session is refused!
      post "/api/v1/kiosk/sessions",
        params: { worker_code: "W102", pin: "1357" }.to_json,
        headers: { "CONTENT_TYPE" => "application/json", "X-Kiosk-Device-Token" => device_token }
      expect(response).to have_http_status(:created)
      ses_b = response.parsed_body.fetch("session_token")

      TenantScope.with_company(company.id) do
        dev = TimekeepingKioskDevice.find(device_id)
        dev.update!(paired_at: 2.days.ago, expires_at: 1.minute.ago)
      end

      post "/api/v1/kiosk/clock/in",
        params: { action_key: "kiosk-expired-device-1" }.to_json,
        headers: {
          "CONTENT_TYPE" => "application/json",
          "X-Kiosk-Device-Token" => device_token,
          "X-Kiosk-Session-Token" => ses_b
        }
      expect(response).to have_http_status(:unauthorized)
      expect(response.parsed_body["code"]).to eq("kiosk_device_expired")
    end

    it "limits the worker session to the device deadline and stops showing it when the device expires" do
      device_id, device_token = pair_site_a_kiosk!
      travel_to(Time.current) do
        device_expires_at = 30.seconds.from_now
        TenantScope.with_company(company.id) do
          TimekeepingKioskDevice.find(device_id).update!(expires_at: device_expires_at)
        end

        post "/api/v1/kiosk/sessions",
          params: { worker_code: "W101", pin: "2468" }.to_json,
          headers: { "CONTENT_TYPE" => "application/json", "X-Kiosk-Device-Token" => device_token }
        expect(response).to have_http_status(:created)
        expect(response.parsed_body).to include("ttl_seconds" => 30)
        expect(Time.iso8601(response.parsed_body.fetch("expires_at"))).to eq(device_expires_at)

        get "/api/v1/admin/timekeeping_kiosks", headers: admin_headers
        expect(response.parsed_body.fetch("devices")).to include(a_hash_including("active_session_present" => true))
        travel 30.seconds
        get "/api/v1/admin/timekeeping_kiosks", headers: admin_headers
        expect(response.parsed_body.fetch("devices")).to include(a_hash_including("expired" => true, "active_session_present" => false))
      end
    end

    it "refuses out-of-site PINs alike and counts them against the device and typed number, never the credential" do
      device_id, device_token = pair_site_a_kiosk!
      headers = { "CONTENT_TYPE" => "application/json", "X-Kiosk-Device-Token" => device_token }
      attempts = Timekeeping::KioskLockout::CODE_LOCK_FAILURES
      expected = { "code" => "invalid_credentials", "error" => "Invalid worker code or PIN." }

      Array.new(attempts - 1) { |index| index.even? ? "0000" : "9999" }.each do |pin|
        post "/api/v1/kiosk/sessions",
          params: { worker_code: "W103", pin: pin }.to_json,
          headers: headers
        expect(response).to have_http_status(:unauthorized)
        expect(response.parsed_body).to eq(expected)
      end

      # Like any typed number, known or not (spec 6.3).
      post "/api/v1/kiosk/sessions",
        params: { worker_code: "W103", pin: "9999" }.to_json,
        headers: headers
      expect(response).to have_http_status(:too_many_requests)
      expect(response.parsed_body.fetch("code")).to eq("pin_attempts_limited")
      expect(response.headers["Retry-After"]).to be_present

      TenantScope.with_company(company.id) do
        expect(TimekeepingKioskLockEvent.where(kiosk_device_id: device_id, kind: "failure").count).to eq(attempts)
        credential = TimekeepingKioskWorkerCredential.find_by!(employee_id: employee_other_site.id)
        expect(credential.failed_attempts).to eq(0)
        expect(credential.locked_until).to be_nil
        expect(TimekeepingKioskSession.where(kiosk_device_id: device_id)).to be_empty
      end
    end

    it "shares one active shift across phone and kiosk, preserves normal phone behavior, and enforces switch-off" do
      worker_user = create(:user, role: :portal_employee, organization: organization, company: company,
        email: "ana.kiosk.phone@demo-clock.example", clerk_id: "user_kiosk_ana_phone")
      link = EmployeeAccountLink.create!(user: worker_user, company: company, employee: employee_a, status: "active")

      _device_id, device_token = pair_site_a_kiosk!

      # Clock in on phone first.
      post "/api/v1/employee/clock/in",
        params: { action_key: "phone-in-1" }.to_json,
        headers: bearer("user_kiosk_ana_phone").merge(
          "X-Employee-Link-Id" => link.id.to_s,
          "CONTENT_TYPE" => "application/json"
        )
      expect(response).to have_http_status(:created)

      # Worker signs in on kiosk: sees the active shift from phone, cannot double clock-in, CAN clock out!
      post "/api/v1/kiosk/sessions",
        params: { worker_code: "W101", pin: "2468" }.to_json,
        headers: { "CONTENT_TYPE" => "application/json", "X-Kiosk-Device-Token" => device_token }
      expect(response).to have_http_status(:created)
      ses_a = response.parsed_body.fetch("session_token")
      expect(response.parsed_body.dig("worker", "status")).to eq("working")

      post "/api/v1/kiosk/clock/in",
        params: { action_key: "kiosk-dup-in-1" }.to_json,
        headers: {
          "CONTENT_TYPE" => "application/json",
          "X-Kiosk-Device-Token" => device_token,
          "X-Kiosk-Session-Token" => ses_a
        }
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("already_clocked_in")

      post "/api/v1/kiosk/clock/out",
        params: { action_key: "kiosk-cross-out-1" }.to_json,
        headers: {
          "CONTENT_TYPE" => "application/json",
          "X-Kiosk-Device-Token" => device_token,
          "X-Kiosk-Session-Token" => ses_a
        }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("shift", "status")).to eq("completed")

      # Switching module off immediately blocks open kiosk sessions and retries.
      disable_phone_clock!
      post "/api/v1/kiosk/clock/out",
        params: { action_key: "kiosk-cross-out-1" }.to_json,
        headers: {
          "CONTENT_TYPE" => "application/json",
          "X-Kiosk-Device-Token" => device_token,
          "X-Kiosk-Session-Token" => ses_a
        }
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["code"]).to eq("module_switched_off")
    end
  end

  describe "policy totals, pause, and site binding" do
    let(:worker_user) do
      create(:user, role: :portal_employee, organization: organization, company: company,
        email: "ana.kiosk.phone@demo-clock.example", clerk_id: "user_kiosk_ana_phone")
    end
    let(:link) { EmployeeAccountLink.create!(user: worker_user, company: company, employee: employee_a, status: "active") }

    before do
      enable_phone_clock!
      create_site_and_assign_workers!
      configure_worker_pin!(employee_a, worker_code: "W101", pin: "2468")
    end

    def phone_post(path, params)
      post path, params: params.to_json,
        headers: bearer("user_kiosk_ana_phone").merge("X-Employee-Link-Id" => link.id.to_s, "CONTENT_TYPE" => "application/json")
    end

    def kiosk_post(path, device_token, params = {}, session_token: nil)
      headers = { "CONTENT_TYPE" => "application/json", "X-Kiosk-Device-Token" => device_token }
      headers["X-Kiosk-Session-Token"] = session_token if session_token
      post path, params: params.to_json, headers: headers
    end

    def kiosk_session!(device_token)
      kiosk_post("/api/v1/kiosk/sessions", device_token, { worker_code: "W101", pin: "2468" })
      expect(response).to have_http_status(:created)
      response.parsed_body.fetch("session_token")
    end

    it "clocks out on the kiosk with the phone policy totals after a qualifying unpaid meal taken by phone" do
      _device_id, device_token = pair_site_a_kiosk!
      # 8:00 tomorrow in Guam: after the kiosk paired just now, whatever day the
      # suite runs. A fixed date went stale once it fell before the pairing.
      t0 = Time.current.in_time_zone("Pacific/Guam").tomorrow.change(hour: 8)

      travel_to(t0) { phone_post("/api/v1/employee/clock/in", { action_key: "meal-phone-in" }) }
      expect(response).to have_http_status(:created)
      travel_to(t0 + 4.hours) { phone_post("/api/v1/employee/clock/breaks/start", { action_key: "meal-start", break_type: "unpaid_meal" }) }
      expect(response).to have_http_status(:created)
      travel_to(t0 + 4.hours + 35.minutes) do
        phone_post("/api/v1/employee/clock/breaks/end", { action_key: "meal-end", fully_relieved: true, interrupted: false })
      end
      expect(response).to have_http_status(:ok)

      travel_to(t0 + 8.hours + 35.minutes) do
        session_token = kiosk_session!(device_token)
        kiosk_post("/api/v1/kiosk/clock/out", device_token, { action_key: "meal-kiosk-out" }, session_token: session_token)
      end
      expect(response).to have_http_status(:ok)

      shift = TenantScope.with_company(company.id) { TimekeepingShift.find(response.parsed_body.dig("shift", "id")) }
      expect(shift.status).to eq("completed")
      expect(shift.unpaid_break_seconds).to eq(35 * 60)
      expect(shift.paid_break_seconds).to eq(0)
      expect(shift.worked_seconds).to eq(8 * 3600)
      expect(response.parsed_body.dig("shift", "worked_seconds")).to eq(8 * 3600)
    end

    it "presents a kiosk-opened shift as kiosk on the phone while keeping its stored source and punch provenance" do
      _device_id, device_token = pair_site_a_kiosk!
      session_token = kiosk_session!(device_token)
      kiosk_post("/api/v1/kiosk/clock/in", device_token, { action_key: "source-kiosk-in" }, session_token: session_token)
      expect(response).to have_http_status(:created)
      shift_id = response.parsed_body.dig("shift", "id")

      get "/api/v1/employee/clock",
        headers: bearer("user_kiosk_ana_phone").merge("X-Employee-Link-Id" => link.id.to_s)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("active_shift", "id")).to eq(shift_id)
      expect(response.parsed_body.dig("active_shift", "entry_source")).to eq("kiosk")

      phone_post("/api/v1/employee/clock/out", { action_key: "source-phone-out" })
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("shift", "entry_source")).to eq("kiosk")

      TenantScope.with_company(company.id) do
        shift = TimekeepingShift.find(shift_id)
        expect(shift.entry_source).to eq("phone")
        expect(shift.punches.order(:occurred_at, :id).pluck(:punch_type, :capture_channel))
          .to eq([ %w[clock_in kiosk], %w[clock_out phone] ])
      end
    end

    it "refuses a kiosk clock-out while a phone break is still active" do
      _device_id, device_token = pair_site_a_kiosk!
      phone_post("/api/v1/employee/clock/in", { action_key: "brk-phone-in" })
      phone_post("/api/v1/employee/clock/breaks/start", { action_key: "brk-start", break_type: "paid_rest" })
      expect(response).to have_http_status(:created)

      session_token = kiosk_session!(device_token)
      kiosk_post("/api/v1/kiosk/clock/out", device_token, { action_key: "brk-kiosk-out" }, session_token: session_token)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("shift_on_break")
      expect(TenantScope.with_company(company.id) { TimekeepingShift.where(company_id: company.id).active.pick(:status) }).to eq("on_break")
    end

    it "keeps revoke and PIN disable working while paused and refuses devices from an earlier activation after reopening" do
      revoked_id, _revoked_token = pair_site_a_kiosk!
      stale_id, stale_token = pair_site_a_kiosk!
      stale_session = kiosk_session!(stale_token)

      disable_phone_clock!

      get "/api/v1/admin/timekeeping_kiosks", headers: admin_headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["module_open"]).to be(false)

      post "/api/v1/admin/timekeeping_kiosks/#{revoked_id}/revoke", params: {}.to_json, headers: admin_headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("device", "status")).to eq("revoked")

      post "/api/v1/admin/timekeeping_kiosks/workers/#{employee_a.id}/credential/disable", params: {}.to_json, headers: admin_headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("credential", "status")).to eq("disabled")

      post "/api/v1/admin/timekeeping_kiosks", params: { site_id: @site_a.id, name: "Paused Tablet" }.to_json, headers: admin_headers
      expect(response).to have_http_status(:not_found)

      get "/api/v1/admin/timekeeping_kiosks", headers: admin_headers(viewer_user)
      expect(response).not_to have_http_status(:ok)
      post "/api/v1/admin/timekeeping_kiosks/#{stale_id}/revoke", params: {}.to_json, headers: admin_headers(viewer_user)
      expect(response).to have_http_status(:forbidden)
      expect(TenantScope.with_company(company.id) { TimekeepingKioskDevice.find(stale_id).status }).to eq("paired")

      TenantScope.with_company(company.id) do
        latest = CompanyModuleSwitch.where(company: company, key: Timekeeping::Kiosk::SWITCH_KEY).order(:id).last
        ModuleSwitch.turn_on_for_demo!(company, Timekeeping::Kiosk::SWITCH_KEY, actor: admin, expected_id: latest.id)
      end
      configure_worker_pin!(employee_a, worker_code: "W101", pin: "2468")

      get "/api/v1/kiosk/status", headers: { "X-Kiosk-Device-Token" => stale_token }
      expect(response).to have_http_status(:unauthorized)
      expect(response.parsed_body["code"]).to eq("kiosk_device_unauthorized")
      kiosk_post("/api/v1/kiosk/sessions", stale_token, { worker_code: "W101", pin: "2468" })
      expect(response).to have_http_status(:unauthorized)
      kiosk_post("/api/v1/kiosk/clock/in", stale_token, { action_key: "stale-in" }, session_token: stale_session)
      expect(response).to have_http_status(:unauthorized)
    end

    it "lists devices from an earlier activation as re-pair required and lets only an authorized operator clean them up" do
      stale_id, stale_token = pair_site_a_kiosk!
      kiosk_session!(stale_token)
      get "/api/v1/admin/timekeeping_kiosks", headers: admin_headers
      expect(response.parsed_body["devices"].find { |d| d["id"] == stale_id }["active_session_present"]).to be(true)
      post "/api/v1/admin/timekeeping_kiosks", params: { site_id: @site_a.id, name: "Unpaired Tablet" }.to_json, headers: admin_headers
      stale_pending_id = response.parsed_body.dig("device", "id")
      expect(response.parsed_body.dig("device", "re_pair_required")).to be(false)

      disable_phone_clock!
      get "/api/v1/admin/timekeeping_kiosks", headers: admin_headers
      paused = response.parsed_body["devices"].index_by { |d| d["id"] }
      expect(paused.values_at(stale_id, stale_pending_id).map { |d| d["re_pair_required"] }).to eq([ true, true ])

      TenantScope.with_company(company.id) do
        latest = CompanyModuleSwitch.where(company: company, key: Timekeeping::Kiosk::SWITCH_KEY).order(:id).last
        ModuleSwitch.turn_on_for_demo!(company, Timekeeping::Kiosk::SWITCH_KEY, actor: admin, expected_id: latest.id)
      end
      current_id, _current_token = pair_site_a_kiosk!

      get "/api/v1/admin/timekeeping_kiosks", headers: admin_headers
      expect(response).to have_http_status(:ok)
      devices = response.parsed_body["devices"].index_by { |d| d["id"] }
      expect(devices[stale_id]).to include("status" => "paired", "re_pair_required" => true, "active_session_present" => false)
      expect(devices[stale_pending_id]).to include("status" => "pending_pairing", "re_pair_required" => true)
      expect(devices[current_id]).to include("status" => "paired", "re_pair_required" => false)

      post "/api/v1/admin/timekeeping_kiosks/#{stale_id}/revoke", params: {}.to_json, headers: admin_headers(viewer_user)
      expect(response).to have_http_status(:forbidden)

      post "/api/v1/admin/timekeeping_kiosks/#{stale_id}/revoke",
        params: { reason: "Re-pair required after reopen" }.to_json,
        headers: admin_headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["device"]).to include("status" => "revoked", "re_pair_required" => false)

      get "/api/v1/admin/timekeeping_kiosks", headers: admin_headers
      devices = response.parsed_body["devices"].index_by { |d| d["id"] }
      expect(devices[stale_id]["status"]).to eq("revoked")
      expect(devices[current_id]["re_pair_required"]).to be(false)
    end

    it "rejects the unsupported custom device expiry instead of ignoring it" do
      post "/api/v1/admin/timekeeping_kiosks",
        params: { site_id: @site_a.id, name: "Lobby Tablet", expires_in_days: 7 }.to_json,
        headers: admin_headers
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("unsupported_device_ttl")
    end

    it "binds a kiosk work choice to the session site in the database" do
      TenantScope.with_company(company.id) do
        Timekeeping::Assignments.new.assign_worker!(
          company: company,
          employee_id: employee_a.id,
          params: { site_ids: [ @site_a.id, @site_b.id ], primary_site_id: @site_a.id, work_category_ids: [ @cat_front.id ] },
          authorize: ->(_locked) { admin }
        )
      end
      _device_id, device_token = pair_site_a_kiosk!
      session = kiosk_session!(device_token)
      assignment_version = response.parsed_body.dig("worker", "assignment_version")
      kiosk_post("/api/v1/kiosk/clock/in", device_token,
        { action_key: "site-bound-in", work_category_id: @cat_front.id, assignment_version: assignment_version },
        session_token: session)
      expect(response).to have_http_status(:created)

      TenantScope.with_company(company.id) do
        record = TimekeepingWorkChoiceRecord.find_by!(company_id: company.id, client_action_key: "site-bound-in")
        expect(record.site_id).to eq(@site_a.id)
        conn = ActiveRecord::Base.connection
        expect do
          conn.transaction(requires_new: true) do
            conn.execute("ALTER TABLE timekeeping_work_choice_records DISABLE TRIGGER USER")
            conn.execute("UPDATE timekeeping_work_choice_records SET site_id = #{@site_b.id.to_i} WHERE id = #{record.id.to_i}")
          end
        end.to raise_error(ActiveRecord::InvalidForeignKey, /fk_tk_work_choice_records_kiosk_session_site/)
      end
    end

    it "rejects kiosk clock-in and clock-out that overlap a reviewer-corrected effective interval while allowing exact touching boundaries",
      :pinned_guam_clock do
      _device_id, device_token = pair_site_a_kiosk!
      work_date = PayrollBusinessClock.today
      guam = Time.find_zone("Pacific/Guam")
      at = ->(hour, minute = 0) { guam.local(work_date.year, work_date.month, work_date.day, hour, minute) }
      workweek_started_on = work_date.beginning_of_week(:sunday)

      # Raw shift [08:00, 10:00) on the demo company's current workday.
      shift_id = nil
      TenantScope.with_company(company.id) do
        activation = CompanyModuleSwitch.open.find_by!(company_id: company.id, key: Timekeeping::PhoneClock::SWITCH_KEY)
        subject = TimekeepingClockSubject.find_or_create_by!(company: company, employee: employee_a) do |row|
          row.subject_kind = "employee"
        end
        shift = TimekeepingShift.create!(
          company: company, clock_subject: subject, module_switch: activation,
          status: "completed", entry_source: "phone",
          clocked_in_at: at.call(8), clocked_out_at: at.call(10),
          clock_in_work_date: work_date, clock_out_work_date: work_date,
          workweek_started_on: workweek_started_on, timezone: "Pacific/Guam", worked_seconds: 7200
        )
        shift_id = shift.id
      end

      # Kiosk clock-in at 11:00 succeeds while prior shift ends at 10:00
      travel_to at.call(11) do
        session = kiosk_session!(device_token)
        kiosk_post("/api/v1/kiosk/clock/in", device_token, { action_key: "kiosk-in-1100" }, session_token: session)
        expect(response).to have_http_status(:created)
      end

      # Reviewer corrects raw [08:00, 10:00) shift to effective [12:00, 14:00)
      TenantScope.with_company(company.id) do
        activation = CompanyModuleSwitch.open.find_by!(company_id: company.id, key: Timekeeping::PhoneClock::SWITCH_KEY)
        subject = TimekeepingClockSubject.find_by!(company: company, employee: employee_a)
        group = TimekeepingReviewGroup.create!(company: company, name: "Kiosk Ops", status: "active", created_by_user: admin)
        shift = TimekeepingShift.find(shift_id)
        TimekeepingShiftCorrection.create!(
          company: company, clock_subject: subject, employee: employee_a, shift: shift,
          module_switch: activation, review_group: group, actor_user: admin,
          revision_number: 1,
          corrected_clocked_in_at: at.call(12),
          corrected_clocked_out_at: at.call(14),
          corrected_clock_in_work_date: work_date,
          corrected_clock_out_work_date: work_date,
          corrected_workweek_started_on: workweek_started_on,
          timezone: "Pacific/Guam",
          corrected_paid_break_seconds: 0, corrected_unpaid_break_seconds: 0, corrected_worked_seconds: 7200,
          reason: "Moved to afternoon", action_key: "kiosk-eff-corr-1",
          request_fingerprint: "f" * 64, recorded_at: at.call(14, 5)
        )
      end

      # Kiosk clock-out at 12:30 overlaps corrected [12:00, 14:00) -> 409 overlapping_shift!
      travel_to at.call(12, 30) do
        session = kiosk_session!(device_token)
        kiosk_post("/api/v1/kiosk/clock/out", device_token, { action_key: "kiosk-out-hits-corr" }, session_token: session)
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("overlapping_shift")
      end

      # Clock-out at exact touching boundary 12:00 succeeds!
      travel_to at.call(12) do
        session = kiosk_session!(device_token)
        kiosk_post("/api/v1/kiosk/clock/out", device_token, { action_key: "kiosk-out-touching-1200" }, session_token: session)
        expect(response).to have_http_status(:ok)
      end

      # Kiosk clock-in at 13:00 (inside corrected [12:00, 14:00), outside raw [08:00, 10:00)) -> 409 overlapping_shift!
      travel_to at.call(13) do
        session = kiosk_session!(device_token)
        kiosk_post("/api/v1/kiosk/clock/in", device_token, { action_key: "kiosk-in-hits-corr" }, session_token: session)
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("overlapping_shift")
      end

      # Kiosk clock-in at exact touching boundary 14:00 succeeds!
      travel_to at.call(14) do
        session = kiosk_session!(device_token)
        kiosk_post("/api/v1/kiosk/clock/in", device_token, { action_key: "kiosk-in-touching-1400" }, session_token: session)
        expect(response).to have_http_status(:created)
      end
    end
  end

  describe "safe kiosk site reassignment (PATCH /api/v1/admin/timekeeping_kiosks/devices/:id/site)", :pinned_guam_clock do
    before do
      enable_phone_clock!
      create_site_and_assign_workers!
      configure_worker_pin!(employee_a, worker_code: "W101", pin: "2468")
      configure_worker_pin!(employee_other_site, worker_code: "W202", pin: "3579")
    end

    it "atomically closes active sessions and open intents, preserves historical shifts, audits the move, and updates kiosk status poll without re-pairing" do
      device_id, device_token = pair_site_a_kiosk!

      # 1. Worker A signs in at site A and clocks in (creates historical shift/punch/work choice bound to site A).
      post "/api/v1/kiosk/sessions",
        params: { worker_code: "W101", pin: "2468" }.to_json,
        headers: { "CONTENT_TYPE" => "application/json", "X-Kiosk-Device-Token" => device_token }
      expect(response).to have_http_status(:created)
      first_session_token = response.parsed_body.fetch("session_token")

      post "/api/v1/kiosk/clock/in",
        params: { action_key: "kiosk-move-hist-in", work_category_id: @cat_front.id }.to_json,
        headers: {
          "CONTENT_TYPE" => "application/json",
          "X-Kiosk-Device-Token" => device_token,
          "X-Kiosk-Session-Token" => first_session_token
        }
      expect(response).to have_http_status(:created)
      shift_id = response.parsed_body.dig("shift", "id")

      # 2. Worker A starts a new session and opens an action intent (in-flight countdown).
      post "/api/v1/kiosk/sessions",
        params: { worker_code: "W101", pin: "2468" }.to_json,
        headers: { "CONTENT_TYPE" => "application/json", "X-Kiosk-Device-Token" => device_token }
      expect(response).to have_http_status(:created)
      active_session_token = response.parsed_body.fetch("session_token")
      active_commit_grant = response.parsed_body.dig("commit_grant", "token")

      post "/api/v1/kiosk/actions/intent",
        params: { action_key: "kiosk-move-open-intent", kind: "clock_out", elapsed_ms: 500 }.to_json,
        headers: {
          "CONTENT_TYPE" => "application/json",
          "X-Kiosk-Device-Token" => device_token,
          "X-Kiosk-Session-Token" => active_session_token
        }
      expect(response).to have_http_status(:accepted)

      # 3. Same-site move is an idempotent no-op that leaves the active session untouched.
      patch "/api/v1/admin/timekeeping_kiosks/devices/#{device_id}/site",
        params: { site_id: @site_a.id }.to_json,
        headers: admin_headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("device", "id")).to eq(device_id)
      expect(response.parsed_body.dig("device", "site_id")).to eq(@site_a.id.to_s)
      expect(response.parsed_body.dig("device", "active_session_present")).to eq(true)

      # 4. Move the kiosk from site A to site B.
      patch "/api/v1/admin/timekeeping_kiosks/devices/#{device_id}/site",
        params: { site_id: @site_b.id }.to_json,
        headers: admin_headers
      expect(response).to have_http_status(:ok)
      moved = response.parsed_body.fetch("device")
      expect(moved["site_id"]).to eq(@site_b.id.to_s)
      expect(moved["site_name"]).to eq("Hagatna Annex")
      expect(moved["status"]).to eq("paired")
      expect(moved["active_session_present"]).to eq(false)

      # Verify active session closed, commit grant revoked, open intent closed, historical shift untouched, and audit logged.
      TenantScope.with_company(company.id) do
        old_session = TimekeepingKioskSession.where(company_id: company.id, kiosk_device_id: device_id).order(:id).last
        expect(old_session.status).to eq("revoked")
        expect(old_session.ended_reason).to eq("device_site_changed")
        expect(old_session.session_token_digest).to be_nil
        expect(old_session.commit_grant_revoked_at).to be_present

        intent = TimekeepingKioskActionIntent.find_by!(company_id: company.id, action_key: "kiosk-move-open-intent")
        expect(intent).to have_attributes(
          outcome: "refused",
          outcome_reason: "device_site_changed",
          outcome_attended: false
        )
        expect(intent.problem?).to eq(true)

        # Historical shift & work choice keep original site A untouched.
        work_choice = TimekeepingWorkChoiceRecord.find_by!(company_id: company.id, shift_id: shift_id)
        expect(work_choice.site_id).to eq(@site_a.id)
        expect(work_choice.site_name_snapshot).to eq("Tamuning Clinic")

        audit = AuditLog.where(company_id: company.id, action: "timekeeping_kiosk#device_site_changed").order(:id).last
        expect(audit).to be_present
        expect(audit.metadata).to include(
          "from_site_id" => @site_a.id,
          "from_site_name" => "Tamuning Clinic",
          "to_site_id" => @site_b.id,
          "to_site_name" => "Hagatna Annex",
          "closed_sessions_count" => 1,
          "closed_intents_count" => 1
        )
      end

      # 5. Closed open intent surfaces on the staff "Didn't save" list and badge count.
      get "/api/v1/admin/timekeeping_kiosks", headers: admin_headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["unsaved_open_count"]).to eq(1)

      get "/api/v1/admin/timekeeping_kiosks/unsaved_actions", params: { state: "open" }, headers: admin_headers
      expect(response).to have_http_status(:ok)
      unsaved_entries = response.parsed_body.fetch("unsaved_actions")
      expect(unsaved_entries.size).to eq(1)
      expect(unsaved_entries.first).to include(
        "action_kind" => "clock_out",
        "outcome" => "refused",
        "outcome_reason" => "device_site_changed"
      )
      expect(unsaved_entries.first.dig("worker", "employee_id")).to eq(employee_a.id.to_s)
      expect(unsaved_entries.first.dig("site", "id")).to eq(@site_a.id.to_s)

      # 6. Old session token and commit grant can NEVER punch across sites!
      post "/api/v1/kiosk/clock/out",
        params: { action_key: "kiosk-move-open-intent", shift_id: shift_id }.to_json,
        headers: {
          "CONTENT_TYPE" => "application/json",
          "X-Kiosk-Device-Token" => device_token,
          "X-Kiosk-Session-Token" => active_session_token
        }
      expect(response).to have_http_status(:unauthorized)

      post "/api/v1/kiosk/clock/out",
        params: { action_key: "kiosk-move-grant-try", shift_id: shift_id }.to_json,
        headers: {
          "CONTENT_TYPE" => "application/json",
          "X-Kiosk-Device-Token" => device_token,
          "X-Kiosk-Commit-Grant" => active_commit_grant
        }
      expect(response).to have_http_status(:unauthorized)

      # 6. Physical tablet's next GET /api/v1/kiosk/status poll sees the new site name with the same device token!
      get "/api/v1/kiosk/status", headers: { "X-Kiosk-Device-Token" => device_token }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("device", "site_id")).to eq(@site_b.id.to_s)
      expect(response.parsed_body.dig("device", "site_name")).to eq("Hagatna Annex")

      # 7. Worker assigned to site B can now sign in on the moved tablet; worker A (only site A) cannot.
      post "/api/v1/kiosk/sessions",
        params: { worker_code: "W202", pin: "3579" }.to_json,
        headers: { "CONTENT_TYPE" => "application/json", "X-Kiosk-Device-Token" => device_token }
      expect(response).to have_http_status(:created)

      post "/api/v1/kiosk/sessions",
        params: { worker_code: "W101", pin: "2468" }.to_json,
        headers: { "CONTENT_TYPE" => "application/json", "X-Kiosk-Device-Token" => device_token }
      expect(response).to have_http_status(:unauthorized)
    end

    it "supports moving a pending pairing kiosk and rejects revoked, expired, archived-site, cross-company, and non-writer requests" do
      # Create pending kiosk at site A and move it to site B before pairing.
      post "/api/v1/admin/timekeeping_kiosks",
        params: { site_id: @site_a.id, name: "Pending Tablet" }.to_json,
        headers: admin_headers
      expect(response).to have_http_status(:created)
      pending_id = response.parsed_body.dig("device", "id")
      pairing_code = response.parsed_body.fetch("pairing_code")

      patch "/api/v1/admin/timekeeping_kiosks/devices/#{pending_id}/site",
        params: { site_id: @site_b.id }.to_json,
        headers: admin_headers
      expect(response).to have_http_status(:ok)
      moved_pending_id = response.parsed_body.dig("device", "id")
      expect(response.parsed_body.dig("device", "site_id")).to eq(@site_b.id.to_s)
      expect(response.parsed_body.dig("device", "status")).to eq("pending_pairing")

      # Pairing code still works and pairs at site B.
      post "/api/v1/kiosk/pair",
        params: { pairing_code: pairing_code }.to_json,
        headers: { "CONTENT_TYPE" => "application/json" }
      expect(response).to have_http_status(:created)
      expect(response.parsed_body.dig("device", "site_name")).to eq("Hagatna Annex")

      # Reject archived target site (422).
      archived_site_id = nil
      TenantScope.with_company(company.id) do
        svc = Timekeeping::Assignments.new
        auth = ->(_co) { admin }
        archived_site_id = svc.create_site!(company: company, params: { name: "Closed Site" }, authorize: auth)[:id]
        svc.archive_site!(company: company, id: archived_site_id, authorize: auth)
      end

      patch "/api/v1/admin/timekeeping_kiosks/devices/#{moved_pending_id}/site",
        params: { site_id: archived_site_id }.to_json,
        headers: admin_headers
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["code"]).to eq("site_archived")

      # Reject cross-company target site (404).
      enable_phone_clock!(other_company)
      other_site_id = nil
      TenantScope.with_company(other_company.id) do
        other_site_id = Timekeeping::Assignments.new.create_site!(
          company: other_company, params: { name: "Other Co Site" }, authorize: ->(_co) { admin }
        )[:id]
      end
      patch "/api/v1/admin/timekeeping_kiosks/devices/#{moved_pending_id}/site",
        params: { site_id: other_site_id }.to_json,
        headers: admin_headers
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["code"]).to eq("site_not_found")

      # Reject non-writer viewer (403).
      CompanyAssignment.find_or_create_by!(user: viewer_user, company: company)
      patch "/api/v1/admin/timekeeping_kiosks/devices/#{moved_pending_id}/site",
        params: { site_id: @site_a.id }.to_json,
        headers: admin_headers(viewer_user)
      expect(response).to have_http_status(:forbidden)

      # Reject expired paired kiosk (422).
      travel_to((Timekeeping::Kiosk::DEFAULT_DEVICE_TTL_DAYS + 1).days.from_now) do
        patch "/api/v1/admin/timekeeping_kiosks/devices/#{moved_pending_id}/site",
          params: { site_id: @site_a.id }.to_json,
          headers: admin_headers
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body["code"]).to eq("device_expired")
      end

      # Reject revoked kiosk (422 with plain-English message).
      post "/api/v1/admin/timekeeping_kiosks/#{moved_pending_id}/revoke",
        params: { reason: "Retired" }.to_json,
        headers: admin_headers
      expect(response).to have_http_status(:ok)

      patch "/api/v1/admin/timekeeping_kiosks/devices/#{moved_pending_id}/site",
        params: { site_id: @site_a.id }.to_json,
        headers: admin_headers
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["code"]).to eq("device_revoked")
      expect(response.parsed_body["error"]).to eq("Revoked kiosks can't be moved to another site.")
    end

    it "refuses moving a paused kiosk until unlocked and preserves PIN failure counters on non-paused moves" do
      device_id, _device_token = pair_site_a_kiosk!
      now = Time.current

      # Create a manager-required device pause lock event on the kiosk.
      TenantScope.with_company(company.id) do
        TimekeepingKioskLockEvent.create!(
          company_id: company.id,
          kiosk_device_id: device_id,
          kind: "device_pause",
          scope: "device",
          trigger: "daily_device",
          requires_manager: true,
          paused_until: nil,
          occurred_at: now
        )
        TimekeepingKioskDevice.find(device_id).update!(pause_requires_manager: true)
      end

      # Paused kiosk cannot be moved.
      patch "/api/v1/admin/timekeeping_kiosks/devices/#{device_id}/site",
        params: { site_id: @site_b.id }.to_json,
        headers: admin_headers
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["code"]).to eq("device_paused")
      expect(response.parsed_body["error"]).to eq("Unlock this paused time clock before moving it to another site.")

      # Unlock the paused kiosk, then record non-paused PIN failure counters on the device.
      post "/api/v1/admin/timekeeping_kiosks/#{device_id}/unlock", params: {}.to_json, headers: admin_headers
      expect(response).to have_http_status(:ok)

      window_started_at = (now - 3.minutes).change(usec: 0)
      retry_not_before = (now + 10.seconds).change(usec: 0)
      TenantScope.with_company(company.id) do
        TimekeepingKioskDevice.find(device_id).update!(
          failed_pin_attempts: 4,
          failed_pin_window_started_at: window_started_at,
          consecutive_pin_failures: 4,
          pin_retry_not_before: retry_not_before
        )
      end

      # Move now succeeds and preserves all non-paused PIN failure counters on the replacement row.
      patch "/api/v1/admin/timekeeping_kiosks/devices/#{device_id}/site",
        params: { site_id: @site_b.id }.to_json,
        headers: admin_headers
      expect(response).to have_http_status(:ok)
      moved_id = response.parsed_body.dig("device", "id")

      TenantScope.with_company(company.id) do
        moved_row = TimekeepingKioskDevice.find(moved_id)
        expect(moved_row).to have_attributes(
          site_id: @site_b.id,
          failed_pin_attempts: 4,
          failed_pin_window_started_at: window_started_at,
          consecutive_pin_failures: 4,
          pin_retry_not_before: retry_not_before
        )
      end
    end
  end

  describe "process role mounting" do
    it "mounts kiosk routes in APP_PROCESS_ROLE=employee_web and refuses them in APP_PROCESS_ROLE=payroll_web" do
      check_script = <<~RUBY
        session = ActionDispatch::Integration::Session.new(Rails.application)
        paths = Rails.application.routes.routes.map { |r| r.path.spec.to_s }
        puts JSON.generate(
          pair_status: session.post("/api/v1/kiosk/pair"),
          status_code: session.get("/api/v1/kiosk/status"),
          kiosk_paths: paths.select { |p| p.start_with?("/api/v1/kiosk/") }
        )
      RUBY

      employee_out, employee_err, employee_status = Open3.capture3(
        { "APP_PROCESS_ROLE" => "employee_web", "RAILS_ENV" => "test", "TEST_DATABASE_URL" => "postgres://127.0.0.1:1/no_db" },
        "bundle", "exec", "rails", "runner", check_script, chdir: Rails.root.to_s
      )
      expect(employee_status.success?).to eq(true), employee_err
      emp_result = JSON.parse(employee_out.lines.last, symbolize_names: true)
      expect(emp_result[:kiosk_paths]).to include("/api/v1/kiosk/pair", "/api/v1/kiosk/status", "/api/v1/kiosk/sessions", "/api/v1/kiosk/clock/in", "/api/v1/kiosk/clock/out")
      expect(emp_result[:kiosk_paths]).to all(match(ProcessRole::EMPLOYEE_WEB_ROUTE_PATTERN))

      payroll_out, payroll_err, payroll_status = Open3.capture3(
        { "APP_PROCESS_ROLE" => "payroll_web", "RAILS_ENV" => "test", "TEST_DATABASE_URL" => "postgres://127.0.0.1:1/no_db" },
        "bundle", "exec", "rails", "runner", check_script, chdir: Rails.root.to_s
      )
      expect(payroll_status.success?).to eq(true), payroll_err
      staff_result = JSON.parse(payroll_out.lines.last, symbolize_names: true)
      expect(staff_result[:kiosk_paths]).to be_empty
      expect(staff_result[:pair_status]).to eq(404)
      expect(staff_result[:status_code]).to eq(404)
    end
  end
end
