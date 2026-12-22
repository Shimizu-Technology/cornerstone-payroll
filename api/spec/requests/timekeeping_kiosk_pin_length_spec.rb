# frozen_string_literal: true

require "rails_helper"

# PIN-only PINs from 4 digits (Timekeeping::KioskPinLength): the company's
# shortest allowed PIN, PINs up to 8 digits, the keypad, strict budgets and
# the rotate count. Every PIN here is made up in the test.
RSpec.describe "Kiosk PIN length", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:company) do
    create(:company,
      organization: organization,
      name: "Pin Length Demo Co",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "pin-length-kiosk-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "pin-length-kiosk-demo" })
  end
  let(:admin) { create(:user, role: :super_admin, organization: organization, company: company, clerk_id: "user_pin_length_admin") }
  let(:employee_a) { create(:employee, company: company, department: nil, first_name: "Test", last_name: "Alpha") }
  let(:employee_b) { create(:employee, company: company, department: nil, first_name: "Test", last_name: "Bravo") }
  let(:auth) { ->(_locked) { admin } }

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    saved_key = ENV[Timekeeping::KioskLegacyPins::ENV_NAME]
    ENV[DemoOutbound::ENV_KEY] = "pin.length.kiosk@demo-clock.example"
    ENV.delete(Timekeeping::KioskLegacyPins::ENV_NAME)
    example.run
  ensure
    ENV[DemoOutbound::ENV_KEY] = saved
    saved_key.nil? ? ENV.delete(Timekeeping::KioskLegacyPins::ENV_NAME) : ENV[Timekeeping::KioskLegacyPins::ENV_NAME] = saved_key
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
      ModuleSwitch.turn_on_for_demo!(company, Timekeeping::Kiosk::SWITCH_KEY, actor: admin, expected_id: nil)
      assignments = Timekeeping::Assignments.new
      @site = assignments.create_site!(company: company, params: { name: "Length Site", code: "LEN" }, authorize: auth)[:id]
      [ employee_a, employee_b ].each do |employee|
        assignments.assign_worker!(company: company, employee_id: employee.id,
          params: { site_ids: [ @site ], primary_site_id: @site }, authorize: auth)
      end
    end
  end

  def admin_headers
    bearer(admin.clerk_id).merge("X-Company-Id" => company.id.to_s, "CONTENT_TYPE" => "application/json")
  end

  def pair_kiosk!(name)
    post "/api/v1/admin/timekeeping_kiosks", params: { site_id: @site, name: name }.to_json, headers: admin_headers
    expect(response).to have_http_status(:created), response.body
    device_id = response.parsed_body.dig("device", "id")
    post "/api/v1/kiosk/pair", params: { pairing_code: response.parsed_body.fetch("pairing_code") }.to_json,
      headers: { "CONTENT_TYPE" => "application/json" }
    expect(response).to have_http_status(:created)
    { id: device_id, token: response.parsed_body.fetch("device_token") }
  end

  def sign_in(device, pin)
    post "/api/v1/kiosk/sessions", params: { pin: pin }.to_json,
      headers: { "CONTENT_TYPE" => "application/json", "X-Kiosk-Device-Token" => device[:token] }
    response
  end

  def status_identification(device)
    get "/api/v1/kiosk/status", headers: { "X-Kiosk-Device-Token" => device[:token] }
    response.parsed_body.fetch("identification")
  end

  def update_settings(headers: admin_headers, path: "/api/v1/admin/timekeeping_kiosks/settings", **fields)
    put path, params: fields.to_json, headers: headers
    response
  end

  def assign_pin(employee, **body)
    post "/api/v1/admin/timekeeping_kiosks/workers/#{employee.id}/pin", params: body.to_json, headers: admin_headers
    response
  end

  def workspace_body
    get "/api/v1/admin/timekeeping_kiosks", headers: admin_headers
    expect(response).to have_http_status(:ok)
    response.parsed_body
  end

  def credential_for(employee)
    TenantScope.with_company(company.id) { TimekeepingKioskWorkerCredential.find_by(company_id: company.id, employee_id: employee.id) }
  end

  def reset_retry_wait!(device)
    TenantScope.with_company(company.id) do
      TimekeepingKioskDevice.where(id: device[:id]).update_all(consecutive_pin_failures: 0, pin_retry_not_before: nil)
    end
  end

  def seed_failures!(device, count)
    TenantScope.with_company(company.id) do
      count.times do
        TimekeepingKioskLockEvent.create!(company_id: company.id, kiosk_device_id: device[:id], kind: "failure", scope: "device",
          occurred_at: Time.current)
      end
    end
  end

  def kiosk_alerts
    TenantScope.with_company(company.id) { PortalNotificationEvent.where(company_id: company.id, event_type: "timekeeping_kiosk_paused").count }
  end

  it "keeps a company on 6 digits by default, with the fixed keypad, until a PIN of another length exists" do
    device = pair_kiosk!("Front")
    expect(workspace_body.fetch("settings")).to include("pin_length" => 6, "pin_length_options" => [ 4, 5, 6 ], "pin_max" => 8)
    expect(status_identification(device)).to eq("mode" => "pin_only", "pin_length" => 6)

    expect(assign_pin(employee_a, mode: "generate")).to have_http_status(:ok)
    expect(response.parsed_body.fetch("pin")).to match(/\A\d{6}\z/)
    expect(credential_for(employee_a).pin_digits).to eq(6)
    expect(status_identification(device)).to eq("mode" => "pin_only", "pin_length" => 6)

    expect(assign_pin(employee_b, mode: "custom", pin: "5820")).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body).to include("code" => "invalid_pin", "error" => "PIN must be 6 to 8 digits.")
    expect(assign_pin(employee_b, mode: "custom", pin: "58203917")).to have_http_status(:ok)
    # One 8-digit PIN means the keypad must wait for Continue.
    expect(status_identification(device)).to eq("mode" => "pin_only", "pin_length" => 6, "pin_min" => 6, "pin_max" => 8)
    expect(sign_in(device, "58203917")).to have_http_status(:created)
    expect(workspace_body).to include("pin_rotation_count" => 0)
  end

  it "lets staff lower the minimum to 4: shorter PINs, generated PINs of 4, weak PINs refused, and an audit" do
    device = pair_kiosk!("Front")
    expect(update_settings(pin_length: 4)).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("settings", "pin_length")).to eq(4)
    audit = TenantScope.with_company(company.id) do
      AuditLog.where(company_id: company.id, action: "timekeeping_kiosk#settings_updated").order(:id).last
    end
    expect(audit.metadata).to include("pin_length_from" => 6, "pin_length_to" => 4)
    expect(status_identification(device)).to eq("mode" => "pin_only", "pin_length" => 6, "pin_min" => 4, "pin_max" => 8)

    expect(assign_pin(employee_a, mode: "generate")).to have_http_status(:ok)
    expect(response.parsed_body.fetch("pin")).to match(/\A\d{4}\z/)

    %w[1234 4321 7777 1212].each do |weak|
      expect(assign_pin(employee_b, mode: "custom", pin: weak)).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("code")).to eq("pin_too_simple"), weak
    end
    expect(assign_pin(employee_b, mode: "custom", pin: "5820")).to have_http_status(:ok)
    expect(sign_in(device, "5820")).to have_http_status(:created)
    expect(response.parsed_body.dig("worker", "display_name")).to eq("Test B.")
  end

  it "leaves the minimum to staff: a client manager who may change other kiosk settings can't change it" do
    TenantScope.with_company(company.id) do
      unless ModuleSwitch.on?(company, Timekeeping::PhoneClock::SWITCH_KEY)
        ModuleSwitch.turn_on_for_demo!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: admin, expected_id: nil)
      end
    end
    manager = create(:user, organization: organization, company: company, role: :client, client_access_level: "manager",
      email: ENV.fetch(DemoOutbound::ENV_KEY), clerk_id: "user_pin_length_client_manager")
    CompanyAssignment.create!(user: manager, company: company)
    headers = bearer(manager.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true)
      .merge("X-Company-Id" => company.id.to_s, "CONTENT_TYPE" => "application/json")
    path = "/api/v1/client/timekeeping_kiosks/settings"

    other_status = update_settings(headers: headers, path: path, pairing_duration_days: 30).status
    length = update_settings(headers: headers, path: path, pin_length: 4)
    if other_status == 200
      expect(length).to have_http_status(:forbidden)
      expect(length.parsed_body.fetch("code")).to eq("pin_length_staff_only")
      # Sending the current minimum with other changes is fine.
      expect(update_settings(headers: headers, path: path, pin_length: 6, pairing_duration_days: 30)).to have_http_status(:ok)
    else
      expect(length.status).to eq(other_status)
    end
    expect(workspace_body.dig("settings", "pin_length")).to eq(6)
  end

  it "refuses minimums other than 4, 5 or 6" do
    [ 3, 7, "4", nil ].each do |length|
      expect(update_settings(pin_length: length)).to have_http_status(:unprocessable_entity), length.inspect
      expect(response.parsed_body.fetch("code")).to eq("invalid_pin_length")
    end
    expect(workspace_body.dig("settings", "pin_length")).to eq(6)
  end

  it "keeps shorter PINs working after the minimum goes up, and counts them to rotate" do
    device = pair_kiosk!("Front")
    update_settings(pin_length: 4)
    expect(assign_pin(employee_a, mode: "custom", pin: "5820")).to have_http_status(:ok)
    expect(update_settings(pin_length: 6)).to have_http_status(:ok)

    expect(workspace_body).to include("pin_rotation_count" => 1)
    expect(status_identification(device)).to include("pin_min" => 4, "pin_max" => 8)
    expect(sign_in(device, "5820")).to have_http_status(:created)
    expect(assign_pin(employee_b, mode: "generate").parsed_body.fetch("pin")).to match(/\A\d{6}\z/)

    expect(assign_pin(employee_a, mode: "custom", pin: "582039")).to have_http_status(:ok)
    expect(workspace_body).to include("pin_rotation_count" => 0)
    expect(status_identification(device)).to eq("mode" => "pin_only", "pin_length" => 6)
  end

  it "uses the strict budgets and emails on every pause while a PIN can be shorter than 6" do
    device = pair_kiosk!("Front")
    update_settings(pin_length: 4)
    seed_failures!(device, Timekeeping::KioskLockout::STRICT_DEVICE_HOURLY_FAILURES - 1)

    sign_in(device, "5820")
    expect(response).to have_http_status(:too_many_requests)
    expect(response.parsed_body.fetch("code")).to eq("kiosk_paused")
    expect(kiosk_alerts).to eq(1)
  end

  it "answers every miss the same way, with one dummy check, for any length from 3 to 9 digits" do
    device = pair_kiosk!("Front")
    update_settings(pin_length: 4)
    assign_pin(employee_a, mode: "custom", pin: "5820")

    bodies = []
    misses = %w[582 5821 58213 582139 5821390 58213904 582139047]
    expect(Timekeeping::KioskPinVerifier).to receive(:dummy_verify!).exactly(misses.size).times.and_call_original
    misses.each do |pin|
      reset_retry_wait!(device)
      bodies << [ sign_in(device, pin).status, response.parsed_body ]
    end
    expect(bodies.uniq).to eq([ [ 401, { "code" => "invalid_credentials", "error" => "Invalid worker code or PIN." } ] ])
  end

  it "tells the employee app the company's range, 4 to 8 digits when the minimum is 4" do
    update_settings(pin_length: 4)
    TenantScope.with_company(company.id) do
      Timekeeping::Kiosk.new.assign_worker_pin!(company: company, employee_id: employee_a.id, authorize: auth, mode: "generate")
    end
    worker = create(:user, role: :portal_employee, organization: organization, company: company, name: "Test Alpha",
      email: ENV.fetch(DemoOutbound::ENV_KEY), clerk_id: "user_pin_length_worker")
    link = EmployeeAccountLink.create!(user: worker, company: company, employee: employee_a, status: "active")
    get "/api/v1/employee/kiosk_pin",
      headers: bearer(worker.clerk_id).merge("X-Employee-Link-Id" => link.id.to_s, "CONTENT_TYPE" => "application/json")
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("kiosk_pin")).to include("pin_length" => 4, "pin_max" => 8)
  end
end
