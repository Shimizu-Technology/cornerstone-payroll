# frozen_string_literal: true

require "rails_helper"

# p3.02 (#875): the shared kiosk follows a company's scheduled clocking rules
# once either is saved, and clocks in exactly as before until then.
RSpec.describe "Kiosk scheduled clocking rules", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:guam) { Time.find_zone("Pacific/Guam") }
  let(:organization) { create(:organization) }
  let(:company) do
    create(:company,
      organization: organization,
      name: "Harbor Kiosk Rules Demo Co",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "harbor-kiosk-rules-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "harbor-kiosk-rules-demo" })
  end
  let(:admin) { create(:user, role: :super_admin, organization: organization, company: company, clerk_id: "user_p302_kiosk_admin") }
  let(:employee_a) { create(:employee, company: company, department: nil, first_name: "Ana", last_name: "Cruz") }
  let(:employee_b) { create(:employee, company: company, department: nil, first_name: "Ben", last_name: "Santos") }

  around do |example|
    travel_to(guam.local(2026, 12, 6, 7, 0))
    example.run
  ensure
    travel_back
  end

  before do
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    enable_employee_app!(company, subdomain: true)
    TenantSubdomainRegistry.invalidate!
    TenantScope.with_company(company.id) do
      ModuleSwitch.turn_on_for_demo!(company, Timekeeping::Kiosk::SWITCH_KEY, actor: admin, expected_id: nil)
    end
    KioskSpecHelpers.use_worker_code_and_pin!(company, actor: admin)

    TenantScope.with_company(company.id) do
      assignments = Timekeeping::Assignments.new
      auth = ->(_locked) { admin }
      @site = TimekeepingSite.find(assignments.create_site!(company: company, params: { name: "Tamuning Clinic", code: "TAM" }, authorize: auth)[:id])
      category = assignments.create_work_category!(company: company, params: { name: "Front Desk", code: "FD" }, authorize: auth)[:id]
      [ employee_a, employee_b ].each do |employee|
        assignments.assign_worker!(company: company, employee_id: employee.id,
          params: { site_ids: [ @site.id ], primary_site_id: @site.id, work_category_ids: [ category ], flexible_hours: false }, authorize: auth)
      end
    end
    { employee_a => [ "W101", "2468" ], employee_b => [ "W102", "1357" ] }.each do |employee, (code, pin)|
      put "/api/v1/admin/timekeeping_kiosks/workers/#{employee.id}/credential", params: { worker_code: code, pin: pin }.to_json, headers: admin_headers
      expect(response).to have_http_status(:ok), response.body
    end
    post "/api/v1/admin/timekeeping_schedule_board/shifts",
      params: { employee_ids: [ employee_a.id ], work_dates: [ "2026-12-07" ], start_time_minutes: 540, end_time_minutes: 1020,
                early_clock_in_minutes: 5 }.to_json,
      headers: admin_headers
    expect(response).to have_http_status(:created), response.body
  end

  def admin_headers
    bearer(admin.clerk_id).merge("X-Company-Id" => company.id.to_s, "CONTENT_TYPE" => "application/json")
  end

  def pair_kiosk!
    post "/api/v1/admin/timekeeping_kiosks", params: { site_id: @site.id, name: "Lobby Tablet" }.to_json, headers: admin_headers
    expect(response).to have_http_status(:created), response.body
    code = response.parsed_body.fetch("pairing_code")
    post "/api/v1/kiosk/pair", params: { pairing_code: code }.to_json, headers: { "CONTENT_TYPE" => "application/json" }
    expect(response).to have_http_status(:created), response.body
    response.parsed_body.fetch("device_token")
  end

  def kiosk_post(path, device_token, params = {}, session_token: nil)
    headers = { "CONTENT_TYPE" => "application/json", "X-Kiosk-Device-Token" => device_token }
    headers["X-Kiosk-Session-Token"] = session_token if session_token
    post path, params: params.to_json, headers: headers
  end

  def kiosk_clock_in(device_token, worker_code, pin, key)
    kiosk_post("/api/v1/kiosk/sessions", device_token, { worker_code: worker_code, pin: pin })
    expect(response).to have_http_status(:created), response.body
    kiosk_post("/api/v1/kiosk/clock/in", device_token, { action_key: key }, session_token: response.parsed_body.fetch("session_token"))
  end

  def save_rules!(**rules)
    put "/api/v1/admin/timekeeping_clock_rules",
      params: { early_clock_in_minutes: nil, schedule_required: false, daily_alert_minutes: nil, weekly_alert_minutes: nil,
                expected_lock_version: TenantScope.with_company(company.id) { TimekeepingClockRule.find_by(company_id: company.id)&.lock_version || 0 } }
        .merge(rules).to_json,
      headers: admin_headers
    expect(response).to have_http_status(:ok), response.body
  end

  it "clocks in as before without clock rules, then enforces the company window and a required schedule once they are saved" do
    device_token = pair_kiosk!

    # No rules: the kiosk never applied the schedule window, and still doesn't.
    travel_to(guam.local(2026, 12, 7, 8, 0)) do
      kiosk_clock_in(device_token, "W101", "2468", "kiosk-before-rules")
      expect(response).to have_http_status(:created), response.body
      kiosk_clock_in(device_token, "W102", "1357", "kiosk-ben-before-rules")
      expect(response).to have_http_status(:created), response.body
    end
    travel_to(guam.local(2026, 12, 7, 8, 5)) do
      [ [ "W101", "2468" ], [ "W102", "1357" ] ].each_with_index do |(code, pin), index|
        kiosk_post("/api/v1/kiosk/sessions", device_token, { worker_code: code, pin: pin })
        kiosk_post("/api/v1/kiosk/clock/out", device_token, { action_key: "kiosk-out-#{index}" }, session_token: response.parsed_body.fetch("session_token"))
        expect(response).to have_http_status(:ok), response.body
      end
      save_rules!(early_clock_in_minutes: 15, schedule_required: true)
    end

    travel_to(guam.local(2026, 12, 7, 8, 44)) do
      kiosk_clock_in(device_token, "W101", "2468", "kiosk-too-early")
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "clock_in_too_early", "earliest_clock_in_at" => "2026-12-07T08:45:00+10:00")

      kiosk_clock_in(device_token, "W102", "1357", "kiosk-unscheduled")
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("schedule_required")
    end

    travel_to(guam.local(2026, 12, 7, 8, 46)) do
      kiosk_clock_in(device_token, "W101", "2468", "kiosk-in-window")
      expect(response).to have_http_status(:created), response.body
    end
    expect(TenantScope.with_company(company.id) { TimekeepingShift.where(company_id: company.id).count }).to eq(3)
  end
end
