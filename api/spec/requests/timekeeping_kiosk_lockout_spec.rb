# frozen_string_literal: true

require "rails_helper"

# p1.08 B1 lockout (spec 7.2, 11.3 B1). Wrong PINs go through the real sign-in
# endpoint unless a test says it seeds rows; time moves with travel_to.
RSpec.describe "Kiosk sign-in lockout", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:company) do
    create(:company,
      organization: organization,
      name: "Lockout Demo Co",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "lockout-kiosk-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "lockout-kiosk-demo" })
  end
  let(:admin) { create(:user, role: :super_admin, organization: organization, company: company, clerk_id: "user_lockout_admin") }
  let(:viewer_user) { create(:user, role: :accountant, organization: organization, company: company, clerk_id: "user_lockout_viewer") }
  let(:employee_a) { create(:employee, company: company, department: nil, first_name: "Ana", last_name: "Cruz") }
  let(:employee_b) { create(:employee, company: company, department: nil, first_name: "Ben", last_name: "Santos") }
  let(:employee_other_site) { create(:employee, company: company, department: nil, first_name: "Lina", last_name: "Reyes") }
  let(:start_time) { Time.find_zone("Pacific/Guam").local(2026, 12, 8, 10, 0, 0) }

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = "lockout.kiosk@demo-clock.example"
    travel_to(start_time)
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
      ModuleSwitch.turn_on_for_demo!(company, Timekeeping::Kiosk::SWITCH_KEY, actor: admin, expected_id: nil)
      KioskSpecHelpers.use_worker_code_and_pin!(company, actor: admin)
      assignments = Timekeeping::Assignments.new
      auth = ->(_locked) { admin }
      @site_a = assignments.create_site!(company: company, params: { name: "Tamuning Clinic", code: "TAM" }, authorize: auth)[:id]
      @site_b = assignments.create_site!(company: company, params: { name: "Hagatna Annex", code: "HAG" }, authorize: auth)[:id]
      [ employee_a, employee_b ].each do |employee|
        assignments.assign_worker!(company: company, employee_id: employee.id,
          params: { site_ids: [ @site_a ], primary_site_id: @site_a }, authorize: auth)
      end
      assignments.assign_worker!(company: company, employee_id: employee_other_site.id,
        params: { site_ids: [ @site_b ], primary_site_id: @site_b }, authorize: auth)
      kiosk = Timekeeping::Kiosk.new
      kiosk.configure_worker_credential!(company: company, employee_id: employee_a.id, worker_code: "1101", pin: "2468", authorize: auth)
      kiosk.configure_worker_credential!(company: company, employee_id: employee_b.id, worker_code: "1102", pin: "1357", authorize: auth)
      kiosk.configure_worker_credential!(company: company, employee_id: employee_other_site.id, worker_code: "1103", pin: "9999",
        authorize: auth)
    end
    @unknown_code = 5000
  end

  def admin_headers(user = admin)
    bearer(user.clerk_id).merge("X-Company-Id" => company.id.to_s, "CONTENT_TYPE" => "application/json")
  end

  def pair_kiosk!(name, site_id = @site_a)
    post "/api/v1/admin/timekeeping_kiosks", params: { site_id: site_id, name: name }.to_json, headers: admin_headers
    expect(response).to have_http_status(:created)
    device_id = response.parsed_body.dig("device", "id")
    post "/api/v1/kiosk/pair",
      params: { pairing_code: response.parsed_body.fetch("pairing_code") }.to_json,
      headers: { "CONTENT_TYPE" => "application/json" }
    expect(response).to have_http_status(:created)
    expect(response.parsed_body.fetch("lock")).to eq("state" => "open")
    { id: device_id, token: response.parsed_body.fetch("device_token") }
  end

  def sign_in(device, code, pin)
    post "/api/v1/kiosk/sessions",
      params: { worker_code: code, pin: pin }.to_json,
      headers: { "CONTENT_TYPE" => "application/json", "X-Kiosk-Device-Token" => device[:token] }
    response
  end

  # A wrong PIN on a number nobody has, so no typed-number lock builds up.
  def miss(device)
    sign_in(device, (@unknown_code += 1).to_s, "0000")
  end

  def misses!(device, count)
    count.times do
      miss(device)
      expect(response).to have_http_status(:unauthorized)
      expect(response.parsed_body.fetch("code")).to eq("invalid_credentials")
    end
  end

  def lock_of(device)
    get "/api/v1/kiosk/status", headers: { "X-Kiosk-Device-Token" => device[:token] }
    expect(response).to have_http_status(:ok)
    response.parsed_body.fetch("lock")
  end

  def lock_events
    TenantScope.with_company(company.id) { TimekeepingKioskLockEvent.where(company_id: company.id).order(:id).to_a }
  end

  def failure_count(device = nil)
    lock_events.count { |event| event.kind == "failure" && (device.nil? || event.kiosk_device_id == device[:id].to_i) }
  end

  def seed_failures!(device, count, at: Time.current)
    TenantScope.with_company(company.id) do
      count.times do
        TimekeepingKioskLockEvent.create!(company_id: company.id, kiosk_device_id: device[:id], kind: "failure", scope: "device",
          occurred_at: at)
      end
    end
  end

  def audit_actions
    TenantScope.with_company(company.id) { AuditLog.where(company_id: company.id).pluck(:action) }
  end

  def kiosk_alerts
    TenantScope.with_company(company.id) do
      PortalNotificationEvent.where(company_id: company.id, event_type: "timekeeping_kiosk_paused").order(:id).to_a
    end
  end

  def expect_paused(response, scope:, trigger:, requires_manager:, paused_until: nil)
    expect(response).to have_http_status(:too_many_requests)
    body = response.parsed_body
    expect(body).to include("code" => "kiosk_paused", "scope" => scope, "trigger" => trigger, "requires_manager" => requires_manager)
    if requires_manager
      expect(body.fetch("paused_until")).to be_nil
      expect(body.fetch("retry_after_seconds")).to eq(Timekeeping::KioskLockout::MANAGER_HOLD_RETRY_SECONDS)
    else
      expect(Time.iso8601(body.fetch("paused_until"))).to eq(paused_until)
      expect(body.fetch("retry_after_seconds")).to eq((paused_until - Time.current).ceil)
    end
    expect(response.headers["Retry-After"]).to eq(body.fetch("retry_after_seconds").to_s)
  end

  describe "PIN only short waits" do
    # The company gives every worker a system PIN and switches, as Payroll would.
    before do
      post "/api/v1/admin/timekeeping_kiosks/workers/pins/assign_all", params: {}.to_json, headers: admin_headers
      expect(response).to have_http_status(:ok)
      @pins = response.parsed_body.fetch("pins").to_h { |slip| [ slip.fetch("employee_id").to_i, slip.fetch("pin") ] }
      put "/api/v1/admin/timekeeping_kiosks/settings", params: { identification_mode: "pin_only" }.to_json, headers: admin_headers
      expect(response).to have_http_status(:ok)
    end

    def sign_in_pin(device, pin)
      post "/api/v1/kiosk/sessions", params: { pin: pin }.to_json,
        headers: { "CONTENT_TYPE" => "application/json", "X-Kiosk-Device-Token" => device[:token] }
      response
    end

    def wrong_pin
      @wrong_pin ||= (900_001..999_999).lazy.map { |n| n.to_s }.find { |pin| !@pins.value?(pin) }
    end

    it "gives 3 free tries, then waits 5, 10, 15 and 15 seconds, refusing tries during a wait without counting them" do
      device = pair_kiosk!("Front")
      3.times do
        sign_in_pin(device, wrong_pin)
        expect(response).to have_http_status(:unauthorized)
      end
      expect(lock_of(device)).to eq("state" => "open")

      [ 5, 10, 15, 15 ].each do |seconds|
        sign_in_pin(device, wrong_pin)
        expect(response).to have_http_status(:too_many_requests)
        expect(response.parsed_body).to include("code" => "pin_retry_delay", "retry_after_seconds" => seconds)
        expect(response.headers["Retry-After"]).to eq(seconds.to_s)
        expect(lock_of(device)).to eq("state" => "delay", "retry_after_seconds" => seconds)

        counted = failure_count
        travel 2.seconds
        sign_in_pin(device, @pins.fetch(employee_a.id))
        expect(response.parsed_body).to include("code" => "pin_retry_delay", "retry_after_seconds" => seconds - 2)
        expect(failure_count).to eq(counted)
        travel((seconds - 2).seconds)
      end

      # No typed-number lock in PIN-only mode: 7 misses are only waits.
      expect(lock_events.select { |event| event.kind == "failure" }.map(&:code_digest).uniq).to eq([ nil ])
      sign_in_pin(device, @pins.fetch(employee_a.id))
      expect(response).to have_http_status(:created)
      expect(lock_of(device)).to eq("state" => "open")
    end

    it "resets the wait on a sign-in but keeps every failure in the hourly budget" do
      device = pair_kiosk!("Front")
      3.times { sign_in_pin(device, wrong_pin) }
      sign_in_pin(device, @pins.fetch(employee_b.id))
      expect(response).to have_http_status(:created)
      TenantScope.with_company(company.id) do
        expect(TimekeepingKioskDevice.find(device[:id])).to have_attributes(consecutive_pin_failures: 0, pin_retry_not_before: nil)
      end

      sign_in_pin(device, wrong_pin)
      expect(response).to have_http_status(:unauthorized)
      expect(failure_count(device)).to eq(4)

      # 4 real misses plus 15 more make 19; the 20th pauses (the success reset nothing).
      seed_failures!(device, 15)
      sign_in_pin(device, wrong_pin)
      expect_paused(response, scope: "device", trigger: "hourly_device", requires_manager: false,
        paused_until: Time.current + 15.minutes)
    end

    it "lets a pause outrank an active wait" do
      device = pair_kiosk!("Front")
      seed_failures!(device, 16)
      4.times { sign_in_pin(device, wrong_pin) }
      expect_paused(response, scope: "device", trigger: "hourly_device", requires_manager: false,
        paused_until: Time.current + 15.minutes)
      expect(lock_of(device)).to include("state" => "paused")
    end
  end

  describe "rolling device budget" do
    it "counts across the hour rather than a fixed window, and pauses for 15 minutes from the 20th failure" do
      device = pair_kiosk!("Front")
      misses!(device, 1)
      travel_to(start_time + 59.minutes)
      misses!(device, 18)
      miss(device)
      paused_until = Time.current + 15.minutes
      expect_paused(response, scope: "device", trigger: "hourly_device", requires_manager: false, paused_until: paused_until)
      expect(lock_of(device)).to eq(
        "state" => "paused", "scope" => "device", "paused_until" => paused_until.iso8601(3), "retry_after_seconds" => 900,
        "requires_manager" => false, "trigger" => "hourly_device"
      )

      # While paused even the right PIN is refused, and nothing more is counted.
      sign_in(device, "1101", "2468")
      expect(response.parsed_body.fetch("code")).to eq("kiosk_paused")
      expect(failure_count).to eq(20)
      expect(audit_actions).to include("timekeeping_kiosk#paused")
      expect(kiosk_alerts).to be_empty

      travel_to(paused_until)
      expect(lock_of(device)).to eq("state" => "open")
      sign_in(device, "1101", "2468")
      expect(response).to have_http_status(:created)
    end

    it "still pauses at the 20th failure two minutes after where a fixed window would have reset" do
      device = pair_kiosk!("Front")
      # 10 before and 10 after 11:00, a boundary for both a fixed hour and a
      # fixed 15-minute window.
      travel_to(start_time + 59.minutes)
      misses!(device, 10)
      travel_to(start_time + 61.minutes)
      misses!(device, 9)
      miss(device)
      expect_paused(response, scope: "device", trigger: "hourly_device", requires_manager: false,
        paused_until: Time.current + 15.minutes)
    end

    it "pauses again on each failure while the hour holds 20, and the 3rd pause in 24 hours needs a manager" do
      device = pair_kiosk!("Front")
      misses!(device, 19)
      miss(device)
      first_end = Time.current + 15.minutes
      expect_paused(response, scope: "device", trigger: "hourly_device", requires_manager: false, paused_until: first_end)

      travel_to(first_end)
      miss(device)
      second_end = Time.current + 15.minutes
      expect_paused(response, scope: "device", trigger: "hourly_device", requires_manager: false, paused_until: second_end)

      travel_to(second_end)
      miss(device)
      expect_paused(response, scope: "device", trigger: "repeat_pause", requires_manager: true)
      expect(failure_count).to eq(22)
      expect(kiosk_alerts.size).to eq(1)
      expect(kiosk_alerts.first.metadata).to include("trigger" => "repeat_pause", "site_name" => "Tamuning Clinic", "failures" => 22)
      email = PortalNotifications::Email.new(audience: "staff", delivery_mode: "immediate", events: kiosk_alerts)
      expect(email.lines).to include("Possible PIN guessing at Tamuning Clinic: 22 wrong PINs in an hour.")

      # No automatic reopening.
      travel_to(second_end + 23.hours)
      expect(lock_of(device)).to include("state" => "paused", "requires_manager" => true, "paused_until" => nil)

      get "/api/v1/admin/timekeeping_kiosks", headers: admin_headers
      listed = response.parsed_body.fetch("devices").find { |entry| entry["id"] == device[:id] }
      expect(listed.fetch("lock")).to include("state" => "paused", "requires_manager" => true)
      expect(listed.fetch("pause_count_24h")).to eq(3)

      post "/api/v1/admin/timekeeping_kiosks/#{device[:id]}/unlock", headers: admin_headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("device", "lock")).to eq("state" => "open")
      expect(lock_of(device)).to eq("state" => "open")
      unlock = lock_events.last
      expect(unlock).to have_attributes(kind: "unlock", scope: "device", kiosk_device_id: device[:id].to_i, actor_user_id: admin.id)
      expect(audit_actions).to include("timekeeping_kiosk#device_unlocked")
      sign_in(device, "1101", "2468")
      expect(response).to have_http_status(:created)
    end
  end

  describe "daily caps against a paced attacker" do
    it "never trips the hourly budget at 19 an hour, and makes the 60th failure in 24 hours manager-only" do
      device = pair_kiosk!("Front")
      3.times do |hour|
        travel_to(start_time + (hour * 61).minutes)
        misses!(device, 19)
      end
      travel_to(start_time + 183.minutes)
      misses!(device, 2)
      miss(device)
      expect_paused(response, scope: "device", trigger: "daily_device", requires_manager: true)
      expect(failure_count(device)).to eq(60)
      expect(lock_events.select { |event| event.kind == "device_pause" }.map(&:trigger)).to eq([ "daily_device" ])
      expect(kiosk_alerts.size).to eq(1)
    end

    it "trips the company's 100-in-24-hours cap on the 100th failure across two paced devices" do
      device_a = pair_kiosk!("Front")
      device_b = pair_kiosk!("Back")
      quiet = pair_kiosk!("Annex", @site_b)
      2.times do |hour|
        travel_to(start_time + (hour * 61).minutes)
        misses!(device_a, 19)
        misses!(device_b, 19)
      end
      travel_to(start_time + 122.minutes)
      misses!(device_a, 19)
      misses!(device_b, 4)
      miss(device_b)
      expect_paused(response, scope: "company", trigger: "daily_company", requires_manager: true)
      expect(failure_count).to eq(100)
      [ device_a, quiet ].each { |device| expect(lock_of(device)).to include("state" => "paused", "scope" => "company") }
      expect(kiosk_alerts.size).to eq(1)

      post "/api/v1/admin/timekeeping_kiosks/unlock_all", headers: admin_headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to eq("unlocked" => true, "devices_count" => 3)
      [ device_a, device_b, quiet ].each { |device| expect(lock_of(device)).to eq("state" => "open") }
      expect(audit_actions).to include("timekeeping_kiosk#company_unlocked")
    end
  end

  describe "company budget" do
    it "pauses every device for 60 minutes on the 40th failure across three devices and emails the kiosk admins" do
      TenantScope.with_company(company.id) do
        PortalNotificationRecipient.create!(company: company, user: admin)
        PortalNotificationRecipient.create!(company: company, user: viewer_user)
      end
      devices = [ pair_kiosk!("Front"), pair_kiosk!("Back"), pair_kiosk!("Side") ]
      quiet = pair_kiosk!("Annex", @site_b)
      misses!(devices[0], 14)
      misses!(devices[1], 13)
      misses!(devices[2], 12)
      miss(devices[2])
      paused_until = Time.current + 60.minutes
      expect_paused(response, scope: "company", trigger: "hourly_company", requires_manager: false, paused_until: paused_until)

      # Every device, including one with no failures.
      (devices + [ quiet ]).each do |device|
        expect(lock_of(device)).to include("state" => "paused", "scope" => "company", "paused_until" => paused_until.iso8601(3))
      end
      sign_in(quiet, "1103", "9999")
      expect(response.parsed_body.fetch("code")).to eq("kiosk_paused")
      expect(failure_count).to eq(40)

      alert = kiosk_alerts.sole
      expect(alert.metadata).to include("trigger" => "hourly_company", "failures" => 40, "window_minutes" => 60)
      email = PortalNotifications::Email.new(audience: "staff", delivery_mode: "immediate", events: [ alert ])
      expect(email.lines).to include("Possible PIN guessing across your time clocks: 40 wrong PINs in an hour.")
      expect(email.link).to end_with("/companies/#{company.id}/timekeeping-kiosks")
      # Kiosk admins only: listed staff who can manage the company's kiosks.
      recipients = TenantScope.with_company(company.id) { alert.deliveries.pluck(:user_id) }
      expect(recipients).to eq([ admin.id ])

      get "/api/v1/admin/timekeeping_kiosks", headers: admin_headers
      expect(response.parsed_body.fetch("company_lock")).to include("state" => "paused", "scope" => "company", "pause_count_24h" => 1)

      # Reopens by itself after 60 minutes; the next 40 make a manager-only pause.
      travel_to(paused_until)
      expect(lock_of(quiet)).to eq("state" => "open")
      misses!(devices[0], 13)
      misses!(devices[1], 13)
      misses!(quiet, 13)
      miss(quiet)
      expect_paused(response, scope: "company", trigger: "repeat_pause", requires_manager: true)
      travel_to(paused_until + 1.day)
      expect(lock_of(devices[0])).to include("state" => "paused", "requires_manager" => true)
      expect(kiosk_alerts.size).to eq(2)

      post "/api/v1/admin/timekeeping_kiosks/unlock_all", headers: admin_headers
      expect(response).to have_http_status(:ok)
      (devices + [ quiet ]).each { |device| expect(lock_of(device)).to eq("state" => "open") }
      expect(lock_events.last).to have_attributes(kind: "unlock", scope: "company", kiosk_device_id: nil, actor_user_id: admin.id)
    end
  end

  describe "one failure that trips both budgets" do
    it "sends only the company alert, keeping the specific email copy" do
      TenantScope.with_company(company.id) { PortalNotificationRecipient.create!(company: company, user: admin) }
      device = pair_kiosk!("Front")
      # 20 earlier today and 39 in the last hour: the next failure is both the
      # device's 60th in 24 hours and the company's 40th in an hour.
      seed_failures!(device, 20, at: Time.current - 3.hours)
      seed_failures!(device, 39, at: Time.current - 10.minutes)
      miss(device)
      expect_paused(response, scope: "device", trigger: "daily_device", requires_manager: true)

      pauses = lock_events.select(&:pause?)
      expect(pauses.map { |event| [ event.scope, event.trigger ] }).to eq([ %w[company hourly_company], %w[device daily_device] ])
      expect(audit_actions.count("timekeeping_kiosk#paused")).to eq(2)

      alert = kiosk_alerts.sole
      expect(alert.metadata).to include("trigger" => "hourly_company", "failures" => 40, "window_minutes" => 60)
      email = PortalNotifications::Email.new(audience: "staff", delivery_mode: "immediate", events: kiosk_alerts)
      expect(email.lines).to include("Possible PIN guessing across your time clocks: 40 wrong PINs in an hour.")
    end
  end

  describe "unlock semantics" do
    it "restarts a device's counts on a device unlock but leaves the company's, and restarts both on a company unlock" do
      device_a = pair_kiosk!("Front")
      device_b = pair_kiosk!("Back")
      device_c = pair_kiosk!("Side")
      misses!(device_a, 19)
      misses!(device_b, 19)

      post "/api/v1/admin/timekeeping_kiosks/#{device_a[:id]}/unlock", headers: admin_headers
      expect(response).to have_http_status(:ok)
      misses!(device_a, 1) # 1 since the unlock, not 20

      miss(device_c) # the company's 40th: the device unlock didn't restart it
      expect_paused(response, scope: "company", trigger: "hourly_company", requires_manager: false,
        paused_until: Time.current + 60.minutes)

      post "/api/v1/admin/timekeeping_kiosks/unlock_all", headers: admin_headers
      expect(response).to have_http_status(:ok)
      misses!(device_b, 19) # 19 since the company unlock: no device pause
      misses!(device_a, 19) # company count 38 since the unlock: no company pause
      expect([ device_a, device_b, device_c ].map { |device| lock_of(device) }).to all(eq("state" => "open"))
    end

    it "restarts only the worker's number on a worker-number unlock" do
      device = pair_kiosk!("Front")
      4.times { sign_in(device, "1102", "0000") }
      5.times { sign_in(device, "1101", "0000") }
      expect(response.parsed_body.fetch("code")).to eq("pin_attempts_limited")
      sign_in(device, "1101", "2468")
      expect(response.parsed_body.fetch("code")).to eq("pin_attempts_limited")

      locked_until = (Time.current + 15.minutes).iso8601
      get "/api/v1/admin/timekeeping_kiosks", headers: admin_headers
      credentials = response.parsed_body.fetch("workers").to_h { |worker| [ worker["employee_id"], worker["credential"] ] }
      expect(credentials.fetch(employee_a.id.to_s).fetch("locked_until")).to eq(locked_until)
      expect(credentials.fetch(employee_b.id.to_s).fetch("locked_until")).to be_nil

      post "/api/v1/admin/timekeeping_kiosks/workers/#{employee_a.id}/credential/unlock", headers: admin_headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("credential", "employee_id")).to eq(employee_a.id.to_s)
      expect(response.parsed_body.dig("credential", "locked_until")).to be_nil
      get "/api/v1/admin/timekeeping_kiosks", headers: admin_headers
      listed = response.parsed_body.fetch("workers").find { |worker| worker["employee_id"] == employee_a.id.to_s }
      expect(listed.dig("credential", "locked_until")).to be_nil
      unlock = lock_events.last
      expect(unlock).to have_attributes(kind: "unlock", scope: "worker_code", kiosk_device_id: nil, actor_user_id: admin.id,
        code_digest_key_version: Timekeeping::KioskLookupKey::CURRENT_VERSION)
      expect(unlock.code_digest).to eq(
        Timekeeping::KioskLookupKey.digest(purpose: "kiosk-code", company_id: company.id, value: "1101")
      )
      expect(audit_actions).to include("timekeeping_kiosk#worker_code_unlocked")

      sign_in(device, "1101", "2468")
      expect(response).to have_http_status(:created)
      sign_in(device, "1102", "0000") # 1102's count was not restarted
      expect(response.parsed_body.fetch("code")).to eq("pin_attempts_limited")
      expect(failure_count(device)).to eq(10)
    end

    it "honors a per-credential lock from before the lock events table until a manager clears it" do
      device = pair_kiosk!("Front")
      legacy_until = Time.current + 10.minutes
      TenantScope.with_company(company.id) do
        TimekeepingKioskWorkerCredential.find_by!(employee_id: employee_a.id).update_columns(failed_attempts: 5, locked_until: legacy_until)
      end

      sign_in(device, "1101", "2468")
      expect(response).to have_http_status(:too_many_requests)
      expect(response.parsed_body).to include("code" => "pin_attempts_limited", "locked_until" => legacy_until.iso8601(3),
        "retry_after_seconds" => 600)
      expect(failure_count).to eq(0)
      expect(TenantScope.with_company(company.id) { TimekeepingKioskSession.where(company_id: company.id).count }).to eq(0)

      get "/api/v1/admin/timekeeping_kiosks", headers: admin_headers
      listed = response.parsed_body.fetch("workers").find { |worker| worker["employee_id"] == employee_a.id.to_s }
      expect(listed.dig("credential", "locked_until")).to eq(legacy_until.iso8601)

      post "/api/v1/admin/timekeeping_kiosks/unlock_all", headers: admin_headers
      expect(response).to have_http_status(:ok)
      TenantScope.with_company(company.id) do
        expect(TimekeepingKioskWorkerCredential.find_by!(employee_id: employee_a.id))
          .to have_attributes(failed_attempts: 0, locked_until: nil)
      end
      sign_in(device, "1101", "2468")
      expect(response).to have_http_status(:created)
    end

    it "works while the switch is paused and only for staff who manage kiosks" do
      device = pair_kiosk!("Front")
      post "/api/v1/admin/timekeeping_kiosks/#{device[:id]}/unlock", headers: admin_headers(viewer_user)
      expect(response).to have_http_status(:forbidden)
      post "/api/v1/admin/timekeeping_kiosks/unlock_all", headers: admin_headers(viewer_user)
      expect(response).to have_http_status(:forbidden)

      TenantScope.with_company(company.id) do
        open_switch = CompanyModuleSwitch.open.find_by!(company: company, key: Timekeeping::Kiosk::SWITCH_KEY)
        ModuleSwitch.turn_off!(company, Timekeeping::Kiosk::SWITCH_KEY, actor: admin, expected_id: open_switch.id, reason: "Pause")
      end
      post "/api/v1/admin/timekeeping_kiosks/#{device[:id]}/unlock", headers: admin_headers
      expect(response).to have_http_status(:ok)
      post "/api/v1/admin/timekeeping_kiosks/unlock_all", headers: admin_headers
      expect(response).to have_http_status(:ok)
      post "/api/v1/admin/timekeeping_kiosks/workers/#{employee_a.id}/credential/unlock", headers: admin_headers
      expect(response).to have_http_status(:ok)
    end
  end

  describe "admin unlock refusals" do
    it "refuses a revoked device, another company's device, and a worker unlock without kiosk rights" do
      device = pair_kiosk!("Front")
      post "/api/v1/admin/timekeeping_kiosks/#{device[:id]}/revoke", params: {}.to_json, headers: admin_headers
      expect(response).to have_http_status(:ok)
      post "/api/v1/admin/timekeeping_kiosks/#{device[:id]}/unlock", headers: admin_headers
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body.fetch("code")).to eq("already_revoked")

      # A revoked device can never sign in again, so it shows no lock.
      get "/api/v1/admin/timekeeping_kiosks", headers: admin_headers
      listed = response.parsed_body.fetch("devices").find { |entry| entry["id"] == device[:id] }
      expect(listed.fetch("lock")).to be_nil

      other = create(:company, organization: organization, name: "Other Demo Co", payroll_environment: "live", demo: true,
        subdomain_slug: "lockout-kiosk-other",
        test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "lockout-kiosk-other" })
      other_device_id = TenantScope.with_company(other.id) do
        auth = ->(_locked) { admin }
        ModuleSwitch.turn_on_for_demo!(other, Timekeeping::Kiosk::SWITCH_KEY, actor: admin, expected_id: nil)
        site_id = Timekeeping::Assignments.new.create_site!(company: other, params: { name: "Other Site" }, authorize: auth)[:id]
        Timekeeping::Kiosk.new.create_device!(company: other, site_id: site_id, name: "Other Desk", authorize: auth)[:device][:id]
      end
      post "/api/v1/admin/timekeeping_kiosks/#{other_device_id}/unlock", headers: admin_headers
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body.fetch("code")).to eq("device_not_found")

      post "/api/v1/admin/timekeeping_kiosks/workers/#{employee_a.id}/credential/unlock", headers: admin_headers(viewer_user)
      expect(response).to have_http_status(:forbidden)
      expect(lock_events.select { |event| event.kind == "unlock" }).to be_empty
    end
  end

  describe "malformed sign-in input" do
    it "answers 422 invalid_credentials_format and records nothing" do
      device = pair_kiosk!("Front")
      [
        { worker_code: "", pin: "2468" },
        { worker_code: "   ", pin: "2468" },
        { worker_code: "1101" },
        { worker_code: "1101", pin: 2468 },
        { worker_code: "1101", pin: [ "2468" ] }
      ].each do |body|
        post "/api/v1/kiosk/sessions", params: body.to_json,
          headers: { "CONTENT_TYPE" => "application/json", "X-Kiosk-Device-Token" => device[:token] }
        expect(response).to have_http_status(:unprocessable_entity), body.inspect
        expect(response.parsed_body.fetch("code")).to eq("invalid_credentials_format")
      end
      expect(lock_events).to be_empty
    end
  end

  describe "a missing lookup key" do
    it "answers 503 kiosk_unavailable on sign-in and on a worker-number unlock" do
      device = pair_kiosk!("Front")
      allow(Timekeeping::KioskLookupKey).to receive(:key)
        .and_raise(Timekeeping::KioskLookupKey::KeyUnavailable, "Timekeeping kiosk lookup key version 1 is unavailable")

      sign_in(device, "1101", "2468")
      expect(response).to have_http_status(:service_unavailable)
      expect(response.parsed_body).to eq("error" => "Time clock sign-in is temporarily unavailable", "code" => "kiosk_unavailable")

      post "/api/v1/admin/timekeeping_kiosks/workers/#{employee_a.id}/credential/unlock", headers: admin_headers
      expect(response).to have_http_status(:service_unavailable)
      expect(response.parsed_body.fetch("code")).to eq("kiosk_unavailable")
      expect(lock_events).to be_empty
    end
  end

  describe "typed-number locks" do
    it "counts one typed number across devices: 4 failures on tablet A and 1 on tablet B lock it" do
      device_a = pair_kiosk!("Front")
      device_b = pair_kiosk!("Back")
      4.times do
        sign_in(device_a, "1101", "0000")
        expect(response).to have_http_status(:unauthorized)
      end
      sign_in(device_b, "1101", "0000")
      expect(response).to have_http_status(:too_many_requests)
      locked_until = Time.current + 15.minutes
      expect(response.parsed_body).to include("code" => "pin_attempts_limited", "locked_until" => locked_until.iso8601(3),
        "retry_after_seconds" => 900)
      sign_in(device_a, "1101", "2468")
      expect(response.parsed_body.fetch("code")).to eq("pin_attempts_limited")

      # The lock never shows on the shared status.
      expect(lock_of(device_a)).to eq("state" => "open")
      travel_to(locked_until)
      sign_in(device_a, "1101", "2468")
      expect(response).to have_http_status(:created)
    end

    it "locks an unknown number exactly like a known one while another number signs in" do
      device = pair_kiosk!("Front")
      4.times do
        sign_in(device, "7777", "0000")
        expect(response).to have_http_status(:unauthorized)
        expect(response.parsed_body).to eq("code" => "invalid_credentials", "error" => "Invalid worker code or PIN.")
      end
      sign_in(device, "1102", "1357")
      expect(response).to have_http_status(:created)
      sign_in(device, "7777", "0000")
      expect(response.parsed_body).to include("code" => "pin_attempts_limited")
      sign_in(device, "7777", "1234")
      expect(response.parsed_body).to include("code" => "pin_attempts_limited")
      expect(failure_count).to eq(5)
      sign_in(device, "1101", "2468")
      expect(response).to have_http_status(:created)
    end

    it "lets a pause outrank a typed-number lock" do
      device = pair_kiosk!("Front")
      5.times { sign_in(device, "1101", "0000") }
      expect(response.parsed_body.fetch("code")).to eq("pin_attempts_limited")
      misses!(device, 14)
      miss(device)
      expect(response.parsed_body.fetch("code")).to eq("kiosk_paused")
      sign_in(device, "1101", "0000")
      expect_paused(response, scope: "device", trigger: "hourly_device", requires_manager: false,
        paused_until: Time.current + 15.minutes)
    end
  end

  describe "equal timing" do
    it "runs exactly one scrypt derivation on every failure path" do
      device = pair_kiosk!("Front")
      derivations = 0
      allow(OpenSSL::KDF).to receive(:scrypt).and_wrap_original do |original, *args, **options|
        derivations += 1
        original.call(*args, **options)
      end
      expect_one_derivation = lambda do |&block|
        derivations = 0
        block.call
        expect(derivations).to eq(1)
      end
      [
        [ "missing code", "4040", "2468" ],
        [ "unassigned site", "1103", "9999" ],
        [ "wrong-length PIN", "1101", "12" ],
        [ "nine-digit PIN", "1101", "123456789" ],
        [ "wrong PIN", "1102", "0000" ]
      ].each do |label, code, pin|
        expect_one_derivation.call do
          sign_in(device, code, pin)
          expect(response).to have_http_status(:unauthorized), label
          expect(response.parsed_body).to eq("code" => "invalid_credentials", "error" => "Invalid worker code or PIN.")
        end
      end
      expect(failure_count).to eq(5)
    end
  end
end
