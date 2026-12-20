# frozen_string_literal: true

require "rails_helper"

# p3.06 (#879): the cutoff notice and controls over HTTP. Org admins lock,
# move or reset; managers and time supervisors see and acknowledge; kiosk and
# phone workers acknowledge once for both devices, and nothing about the
# notice ever stands between a worker and a punch.
RSpec.describe "Timekeeping cutoff notices and controls", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:guam) { Time.find_zone!("Pacific/Guam") }
  let(:organization) { create(:organization) }
  let!(:company) do
    create(:company, organization: organization, name: "Cutoff Kiosk Demo", payroll_environment: "live", demo: true,
      subdomain_slug: "cutoff-kiosk-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "cutoff-kiosk-demo" })
  end
  let!(:dark_demo) do
    create(:company, organization: organization, name: "Dark Cutoff Demo", payroll_environment: "live", demo: true,
      subdomain_slug: "dark-cutoff-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "dark-cutoff-demo" })
  end
  let!(:real_company) { create(:company, organization: organization, name: "Real Cutoff Client", subdomain_slug: "real-cutoff-co") }

  let!(:org_admin) { create(:user, role: :org_admin, organization: organization, company: company, clerk_id: "user_cutoff_owner") }
  let!(:manager) { create(:user, role: :manager, organization: organization, company: company, clerk_id: "user_cutoff_manager") }
  let!(:supervisor) do
    create(:user, role: :time_supervisor, organization: organization, company: company, clerk_id: "user_cutoff_sup",
      email: "sup.cutoff@demo-clock.example")
  end
  let!(:employee) { create(:employee, company: company, department: nil, first_name: "Ana", last_name: "Cruz") }
  let!(:worker_user) do
    create(:user, role: :portal_employee, organization: organization, company: company, clerk_id: "user_cutoff_ana",
      email: "ana.cutoff@demo-clock.example")
  end
  let!(:link) { EmployeeAccountLink.create!(user: worker_user, company: company, employee: employee, status: "active") }
  let!(:pay_period) do
    create(:pay_period, company: company, start_date: Date.new(2026, 12, 1), end_date: Date.new(2026, 12, 15), pay_date: Date.new(2026, 12, 20))
  end

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = "sup.cutoff@demo-clock.example,ana.cutoff@demo-clock.example"
    travel_to(guam.local(2026, 12, 17, 0, 30))
    example.run
  ensure
    travel_back
    ENV[DemoOutbound::ENV_KEY] = saved
  end

  before do
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    enable_employee_app!(company, subdomain: true)
    TenantSubdomainRegistry.invalidate!
    allow(EmployeeAppSwitch::Enforcement).to receive(:demo_request_allowed?).and_return(true)
    allow(EmployeeLinks).to receive(:demo_request_allowed?).and_return(true)
    allow(EmployeeLinks).to receive(:demo_origin_allowed?).and_return(true)

    TenantScope.with_company(company.id) do
      create(:company_pay_schedule, company: company, confirmed_by: org_admin, time_tracking_cutoff_days: 3)
      ModuleSwitch.turn_on_for_demo!(company, Timekeeping::Cutoff::PARENT_KEY, actor: org_admin, expected_id: nil)
      ModuleSwitch.turn_on_for_demo!(company, Timekeeping::Cutoff::SWITCH_KEY, actor: org_admin, expected_id: nil)
      CompanyAssignment.create!(user: supervisor, company: company, granted_by: org_admin)
      CompanyAssignment.create!(user: manager, company: company, granted_by: org_admin)
    end
    set_time_cutoff_mode!(company, "remind")
    TenantScope.with_company(dark_demo.id) do
      ModuleSwitch.turn_on_for_demo!(dark_demo, Timekeeping::Cutoff::PARENT_KEY, actor: org_admin, expected_id: nil)
    end
  end

  def staff_headers(user, target: company, act: nil)
    bearer(user.clerk_id, **(act ? { act: act } : {})).merge("X-Company-Id" => target.id.to_s, "X-Organization-Id" => target.organization_id.to_s,
      "CONTENT_TYPE" => "application/json")
  end

  def phone_headers
    bearer(worker_user.clerk_id).merge("X-Employee-Link-Id" => link.id.to_s, "CONTENT_TYPE" => "application/json")
  end

  def kiosk_post(path, device_token, params = {}, session_token: nil)
    headers = { "CONTENT_TYPE" => "application/json", "X-Kiosk-Device-Token" => device_token }
    headers["X-Kiosk-Session-Token"] = session_token if session_token
    post path, params: params.to_json, headers: headers
  end

  def change!(user, action, at: nil, version: 0, request_id: SecureRandom.uuid)
    post "/api/v1/admin/timekeeping_cutoff/changes",
      params: { pay_period_id: pay_period.id, lock_action: action, cutoff_at: at&.iso8601, reason: "Holiday week",
                request_id: request_id, expected_notice_version: version }.to_json,
      headers: staff_headers(user)
  end

  # Pairs a tablet for the company's identification mode and returns its device token. @kiosk_sign_in
  # holds what the worker types: a PIN assigned by the system in PIN-only mode, a worker number and
  # PIN otherwise.
  def kiosk_ready!(mode: "pin_only")
    TenantScope.with_company(company.id) do
      assignments = Timekeeping::Assignments.new
      auth = ->(_locked) { org_admin }
      site = TimekeepingSite.find(assignments.create_site!(company: company, params: { name: "Harbor Line", code: "HL" }, authorize: auth)[:id])
      category = TimekeepingWorkCategory.find(
        assignments.create_work_category!(company: company, params: { name: "Line", code: "LN" }, authorize: auth)[:id]
      )
      assignments.assign_worker!(company: company, employee_id: employee.id,
        params: { site_ids: [ site.id ], primary_site_id: site.id, work_category_ids: [ category.id ] }, authorize: auth)
      @site_id = site.id
    end
    put "/api/v1/admin/timekeeping_kiosks/settings", params: { identification_mode: mode }.to_json, headers: staff_headers(org_admin)
    expect(response).to have_http_status(:ok), response.body
    post "/api/v1/admin/timekeeping_kiosks", params: { site_id: @site_id, name: "Line Tablet" }.to_json, headers: staff_headers(org_admin)
    expect(response).to have_http_status(:created), response.body
    post "/api/v1/kiosk/pair", params: { pairing_code: response.parsed_body.fetch("pairing_code") }.to_json,
      headers: { "CONTENT_TYPE" => "application/json" }
    device_token = response.parsed_body.fetch("device_token")
    if mode == "pin_only"
      post "/api/v1/admin/timekeeping_kiosks/workers/#{employee.id}/pin", params: {}.to_json, headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok), response.body
      @kiosk_sign_in = { pin: response.parsed_body.fetch("pin") }
    else
      put "/api/v1/admin/timekeeping_kiosks/workers/#{employee.id}/credential",
        params: { worker_code: "W201", pin: "2468" }.to_json, headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok), response.body
      @kiosk_sign_in = { worker_code: "W201", pin: "2468" }
    end
    device_token
  end

  describe "staff and supervisors" do
    it "shows operators the cutoff, window and controls, and lets them move it with a replay-safe request" do
      get "/api/v1/admin/timekeeping_cutoff", headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok), response.body
      expect(response.headers["Cache-Control"]).to include("no-store")
      body = response.parsed_body
      expect(body).to include("enabled" => true, "can_manage" => true)
      expect(body["cutoff"]).to include("cutoff_at" => "2026-12-17T17:00:00+10:00", "source" => "policy", "stage" => "24h",
        "state" => "scheduled", "notice_version" => 0, "can_lock_now" => true, "can_change" => true, "can_reset" => false,
        "pending_approval_count" => 0)
      expect(body.dig("cutoff", "window")).to include("latest_at" => "2026-12-18T23:59:00+10:00", "lock_now_available_at" => "2026-12-16T00:00:00+10:00")
      expect(body["notice"]).to include("stage" => "24h", "acknowledged" => false)
      expect(response.body).not_to match(/pay_rate|hourly_rate|gross|net_pay|wage/i)

      request_id = SecureRandom.uuid
      change!(org_admin, "change", at: guam.local(2026, 12, 18, 9, 0), request_id: request_id)
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body["cutoff"]).to include("cutoff_at" => "2026-12-18T09:00:00+10:00", "source" => "override",
        "notice_version" => 1, "can_reset" => true)
      expect(response.parsed_body.dig("cutoff", "history").first).to include("action" => "change", "reason" => "Holiday week")

      change!(org_admin, "change", at: guam.local(2026, 12, 18, 9, 0), request_id: request_id)
      expect(response).to have_http_status(:ok)
      expect(response.headers["X-Idempotent-Replay"]).to eq("true")

      change!(org_admin, "reset", version: 0)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("cutoff_changed")

      change!(org_admin, "change", at: guam.local(2026, 12, 19, 9, 0), version: 1)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to match(/two days before payday/)
    end

    it "lets managers and supervisors see and acknowledge the notice but not change the cutoff" do
      get "/api/v1/admin/timekeeping_cutoff", headers: staff_headers(manager)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body["can_manage"]).to be(false)
      expect(response.parsed_body["cutoff"]).not_to include("window", "history", "can_change")
      change!(manager, "lock_now")
      expect(response).to have_http_status(:forbidden)

      get "/api/v1/supervisor/timekeeping_cutoff", headers: staff_headers(supervisor)
      expect(response).to have_http_status(:ok), response.body
      notice = response.parsed_body.fetch("notice")
      post "/api/v1/supervisor/timekeeping_cutoff/acknowledge",
        params: { notice_id: notice["notice_id"], stage: notice["stage"] }.to_json, headers: staff_headers(supervisor)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("notice", "acknowledged")).to be(true)
      get "/api/v1/supervisor/timekeeping_cutoff", headers: staff_headers(supervisor)
      expect(response.parsed_body.dig("notice", "acknowledged")).to be(true)
      get "/api/v1/admin/timekeeping_cutoff", headers: staff_headers(manager)
      expect(response.parsed_body.dig("notice", "acknowledged")).to be(false)

      change!(supervisor, "lock_now")
      expect(response).to have_http_status(:forbidden)
      expect(TenantScope.with_company(company.id) { TimekeepingCutoffEvent.count }).to eq(0)
    end

    it "answers who may change the cutoff before it reads the payload" do
      expect(StaffRolePolicy.capability_for(controller_path: "api/v1/admin/timekeeping_cutoffs", action_name: "change"))
        .to eq(:staff_workspace)
      bad = { pay_period_id: "x", lock_action: "bogus", reason: "", request_id: "nope", expected_notice_version: "later" }.to_json

      [ manager, supervisor ].each do |user|
        post "/api/v1/admin/timekeeping_cutoff/changes", params: bad, headers: staff_headers(user)
        expect(response).to have_http_status(:forbidden), "#{user.role}: #{response.body}"
      end
      post "/api/v1/admin/timekeeping_cutoff/changes", params: bad, headers: staff_headers(org_admin)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(TenantScope.with_company(company.id) { TimekeepingCutoffEvent.count }).to eq(0)
    end

    it "lets a staff member with a time-lock grant move one cutoff, and asks everyone for a fresh sign-in check (W-D)" do
      accountant = create(:user, role: :accountant, organization: organization, company: company, clerk_id: "user_cutoff_accountant")
      CompanyAssignment.create!(user: accountant, company: company, granted_by: org_admin)
      get "/api/v1/admin/timekeeping_cutoff", headers: staff_headers(accountant)
      expect(response).to have_http_status(:forbidden)
      change!(accountant, "change", at: guam.local(2026, 12, 18, 9, 0))
      expect(response.parsed_body["code"]).to eq("cutoff_forbidden")

      grant = TenantScope.with_company(company.id) { create(:timekeeping_lock_grant, company: company, user: accountant, granted_by_user: org_admin) }
      get "/api/v1/admin/timekeeping_cutoff", headers: staff_headers(accountant)
      expect(response.parsed_body).to include("can_manage" => true)
      stale = bearer(accountant.clerk_id, fva: [ 30, 30 ]).merge("X-Company-Id" => company.id.to_s, "CONTENT_TYPE" => "application/json")
      post "/api/v1/admin/timekeeping_cutoff/changes", params: { pay_period_id: pay_period.id }.to_json, headers: stale
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.dig("clerk_error", "reason")).to eq("reverification-error")

      change!(accountant, "change", at: guam.local(2026, 12, 18, 9, 0))
      expect(response).to have_http_status(:created), response.body
      TenantScope.with_company(company.id) do
        expect(AuditLog.where(action: "timekeeping_cutoff#change").last.metadata["authority"]).to eq("source" => "grant", "grant_id" => grant.id)
      end
    end

    it "refuses a View as or Sign in as session on every change and acknowledgment, and still lets it read" do
      impersonator = { "sub" => "user_support" }
      get "/api/v1/admin/timekeeping_cutoff", headers: staff_headers(org_admin, act: impersonator)
      expect(response).to have_http_status(:ok)
      notice = response.parsed_body.fetch("notice")

      post "/api/v1/admin/timekeeping_cutoff/changes",
        params: { pay_period_id: pay_period.id, lock_action: "change", cutoff_at: guam.local(2026, 12, 18, 9, 0).iso8601, reason: "Holiday",
                  request_id: SecureRandom.uuid, expected_notice_version: 0 }.to_json,
        headers: staff_headers(org_admin, act: impersonator)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("cutoff_forbidden")

      # The supervisor workspace refuses every View as and Sign in as session before the cutoff controller runs.
      {
        "/api/v1/admin/timekeeping_cutoff/acknowledge" => [ org_admin, "cutoff_forbidden" ],
        "/api/v1/supervisor/timekeeping_cutoff/acknowledge" => [ supervisor, "view_as_forbidden" ]
      }.each do |path, (user, code)|
        post path, params: { notice_id: notice["notice_id"], stage: notice["stage"] }.to_json, headers: staff_headers(user, act: impersonator)
        expect(response).to have_http_status(:forbidden), "#{path}: #{response.body}"
        expect(response.parsed_body["code"]).to eq(code)
      end
      TenantScope.with_company(company.id) do
        expect(TimekeepingCutoffEvent.count).to eq(0)
        expect(TimekeepingCutoffAcknowledgement.count).to eq(0)
      end

      # The same person signed in as themselves can.
      post "/api/v1/admin/timekeeping_cutoff/acknowledge",
        params: { notice_id: notice["notice_id"], stage: notice["stage"] }.to_json, headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok)
    end

    it "is dark for demo companies without a cutoff mode and for real companies" do
      post "/api/v1/admin/timekeeping_assignments/review_groups",
        params: { name: "Main Team", code: "MAIN" }.to_json, headers: staff_headers(org_admin)
      expect(response).to have_http_status(:created), response.body
      group_id = response.parsed_body.dig("review_group", "id")
      [ manager, supervisor ].each do |reviewer|
        post "/api/v1/admin/timekeeping_assignments/review_groups/#{group_id}/reviewers",
          params: { user_id: reviewer.id }.to_json, headers: staff_headers(org_admin)
        expect(response).to have_http_status(:created), response.body
      end

      CompanyAssignment.create!(user: manager, company: dark_demo, granted_by: org_admin)
      post "/api/v1/admin/timekeeping_assignments/review_groups",
        params: { name: "Dark Team", code: "DARK" }.to_json, headers: staff_headers(org_admin, target: dark_demo)
      expect(response).to have_http_status(:created), response.body
      dark_group_id = response.parsed_body.dig("review_group", "id")
      post "/api/v1/admin/timekeeping_assignments/review_groups/#{dark_group_id}/reviewers",
        params: { user_id: manager.id }.to_json, headers: staff_headers(org_admin, target: dark_demo)
      expect(response).to have_http_status(:created), response.body

      get "/api/v1/admin/timekeeping_reviews", headers: staff_headers(manager)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body["cutoff_controls_enabled"]).to be(true)

      get "/api/v1/supervisor/timekeeping_reviews", headers: staff_headers(supervisor)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body["cutoff_controls_enabled"]).to be(true)

      get "/api/v1/admin/timekeeping_reviews", headers: staff_headers(manager, target: dark_demo)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body["cutoff_controls_enabled"]).to be(false)

      get "/api/v1/admin/timekeeping_cutoff", headers: staff_headers(org_admin, target: dark_demo)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["code"]).to eq("module_switched_off")
      get "/api/v1/admin/timekeeping_cutoff", headers: staff_headers(org_admin, target: real_company)
      expect(response).to have_http_status(:not_found)
    end
  end

  describe "kiosk and phone workers" do
    %w[pin_only worker_code_and_pin].each do |mode|
      it "carries one acknowledgment across kiosk and phone and never blocks a punch with #{mode} sign-in" do
        kiosk_and_phone_acknowledgment!(mode)
      end
    end

    def kiosk_and_phone_acknowledgment!(mode)
      device_token = kiosk_ready!(mode: mode)
      kiosk_post("/api/v1/kiosk/sessions", device_token, @kiosk_sign_in)
      expect(response).to have_http_status(:created), response.body
      session_token = response.parsed_body.fetch("session_token")
      notice = response.parsed_body.fetch("cutoff_notice")
      expect(notice).to include("stage" => "24h", "acknowledged" => false, "cutoff_at" => "2026-12-17T17:00:00+10:00")
      expect(notice.keys).to contain_exactly("notice_id", "stage", "cutoff_at", "time_zone", "period", "acknowledged")
      waiting = { "count" => 0, "cutoff_at" => "2026-12-17T17:00:00+10:00", "cutoff_passed" => false, "time_zone" => "Pacific/Guam",
        "period" => { "start_date" => "2026-12-01", "end_date" => "2026-12-15" } }
      expect(response.parsed_body["waiting_for_approval"]).to eq(waiting)

      # Unacknowledged: the worker still clocks in.
      kiosk_post("/api/v1/kiosk/clock/in", device_token, { action_key: "cutoff-kiosk-in" }, session_token: session_token)
      expect(response).to have_http_status(:created), response.body

      kiosk_post("/api/v1/kiosk/cutoff_notice/acknowledge", device_token,
        { notice_id: notice["notice_id"], stage: notice["stage"] }, session_token: session_token)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("cutoff_notice", "acknowledged")).to be(true)

      get "/api/v1/employee/clock", headers: phone_headers
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body["cutoff_controls_enabled"]).to be(true)

      get "/api/v1/employee/clock/cutoff_notice", headers: phone_headers
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body["cutoff_notice"]).to include("notice_id" => notice["notice_id"], "acknowledged" => true)
      expect(response.parsed_body["waiting_for_approval"]).to eq(waiting)
      expect(response.headers["Cache-Control"]).to include("private").and include("no-store")

      # A moved cutoff is a new notice: the phone asks again, the stale kiosk acknowledgment is refused.
      change!(org_admin, "change", at: guam.local(2026, 12, 17, 20, 0))
      expect(response).to have_http_status(:created), response.body
      get "/api/v1/employee/clock/cutoff_notice", headers: phone_headers
      moved = response.parsed_body.fetch("cutoff_notice")
      expect(moved).to include("acknowledged" => false)
      expect(moved["notice_id"]).not_to eq(notice["notice_id"])
      kiosk_post("/api/v1/kiosk/cutoff_notice/acknowledge", device_token,
        { notice_id: notice["notice_id"], stage: notice["stage"] }, session_token: session_token)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("notice_changed")

      kiosk_post("/api/v1/kiosk/clock/out", device_token, { action_key: "cutoff-kiosk-out" }, session_token: session_token)
      expect(response).to have_http_status(:ok), response.body

      post "/api/v1/employee/clock/cutoff_notice/acknowledge",
        params: { notice_id: moved["notice_id"], stage: moved["stage"] }.to_json, headers: phone_headers
      expect(response).to have_http_status(:ok), response.body
      expect(TenantScope.with_company(company.id) { TimekeepingCutoffAcknowledgement.where(employee_id: employee.id).pluck(:surface) })
        .to contain_exactly("kiosk", "phone")
    end

    it "rechecks the worker under lock before a phone acknowledgment is written" do
      get "/api/v1/employee/clock/cutoff_notice", headers: phone_headers
      notice = response.parsed_body.fetch("cutoff_notice")
      ack = { notice_id: notice["notice_id"], stage: notice["stage"] }.to_json

      # Still eligible when the request authenticated, no longer once the locks are held.
      allow(Timekeeping::PhoneClock).to receive(:can_clock?).and_return(true, false)
      post "/api/v1/employee/clock/cutoff_notice/acknowledge", params: ack, headers: phone_headers
      expect(response).to have_http_status(:not_found)
      expect(response.headers["Cache-Control"]).to include("private").and include("no-store")

      allow(Timekeeping::PhoneClock).to receive(:can_clock?).and_call_original
      allow(EmployeeLinks::SessionFence).to receive(:fenced_for_locked_user?).and_return(true)
      post "/api/v1/employee/clock/cutoff_notice/acknowledge", params: ack, headers: phone_headers
      expect(response).to have_http_status(:unauthorized)
      expect(response.parsed_body["code"]).to eq(EmployeeLinks::SessionFence::SIGN_IN_AGAIN.fetch(:code))
      expect(TenantScope.with_company(company.id) { TimekeepingCutoffAcknowledgement.count }).to eq(0)

      allow(EmployeeLinks::SessionFence).to receive(:fenced_for_locked_user?).and_call_original
      post "/api/v1/employee/clock/cutoff_notice/acknowledge", params: ack, headers: phone_headers
      expect(response).to have_http_status(:ok), response.body
      expect(TenantScope.with_company(company.id) { TimekeepingCutoffAcknowledgement.count }).to eq(1)
    end

    it "refuses a kiosk acknowledgment without a live worker session" do
      device_token = kiosk_ready!
      kiosk_post("/api/v1/kiosk/cutoff_notice/acknowledge", device_token, { notice_id: "1.0.1", stage: "24h" })
      expect(response).to have_http_status(:unauthorized)
      kiosk_post("/api/v1/kiosk/cutoff_notice/acknowledge", "not-a-device", { notice_id: "1.0.1", stage: "24h" }, session_token: "x")
      expect(response).to have_http_status(:unauthorized)
    end

    it "adds nothing to the kiosk or phone while the cutoff mode is off" do
      set_time_cutoff_mode!(company, "off")
      device_token = kiosk_ready!
      kiosk_post("/api/v1/kiosk/sessions", device_token, @kiosk_sign_in)
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body).not_to have_key("cutoff_notice")
      expect(response.parsed_body).not_to have_key("waiting_for_approval")

      get "/api/v1/employee/clock/cutoff_notice", headers: phone_headers
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["code"]).to eq("module_switched_off")
      get "/api/v1/employee/clock", headers: phone_headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["cutoff_controls_enabled"]).to be(false)
    end
  end
end
