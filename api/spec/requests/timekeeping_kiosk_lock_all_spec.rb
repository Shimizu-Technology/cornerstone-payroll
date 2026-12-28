# frozen_string_literal: true

require "rails_helper"

# "Lock all time clocks" (AP-2, AIRE parity): an audited company pause with
# trigger manager_lock that names the manager and a reason, signs everyone
# out, shows its own copy on the tablet, stays out of the wrong-PIN budgets
# and is lifted only by Unlock all.
RSpec.describe "Kiosk lock all", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:company) do
    create(:company,
      organization: organization,
      name: "Lock All Demo Co",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "lock-all-kiosk-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "lock-all-kiosk-demo" })
  end
  let(:admin) { create(:user, role: :super_admin, organization: organization, company: company, clerk_id: "user_lockall_admin") }
  let(:viewer_user) { create(:user, role: :accountant, organization: organization, company: company, clerk_id: "user_lockall_viewer") }
  let(:employee_a) { create(:employee, company: company, department: nil, first_name: "Ana", last_name: "Cruz") }
  let(:employee_b) { create(:employee, company: company, department: nil, first_name: "Ben", last_name: "Santos") }
  let(:employee_other_site) { create(:employee, company: company, department: nil, first_name: "Lina", last_name: "Reyes") }
  let(:start_time) { Time.find_zone("Pacific/Guam").local(2026, 12, 8, 10, 0, 0) }

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = "lockall.kiosk@demo-clock.example,manager@lockall-client.example,viewer@lockall-client.example"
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

  def admin_headers(user = admin, target: company)
    bearer(user.clerk_id).merge("X-Company-Id" => target.id.to_s, "CONTENT_TYPE" => "application/json")
  end

  def pair_kiosk!(name, site_id = @site_a, target: company)
    post "/api/v1/admin/timekeeping_kiosks", params: { site_id: site_id, name: name }.to_json, headers: admin_headers(target: target)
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

  def seed_failures!(device, count, at: Time.current)
    TenantScope.with_company(company.id) do
      count.times do
        TimekeepingKioskLockEvent.create!(company_id: company.id, kiosk_device_id: device[:id], kind: "failure", scope: "device",
          occurred_at: at)
      end
    end
  end

  def lock_all!(reason, user: admin)
    post "/api/v1/admin/timekeeping_kiosks/lock_all", params: { reason: reason }.to_json, headers: admin_headers(user)
    response
  end

  it "locks every tablet with the manager, the reason and an audit row, and signs everyone out" do
    front = pair_kiosk!("Front")
    back = pair_kiosk!("Back")
    expect(sign_in(front, "1101", "2468")).to have_http_status(:created)
    session_token = response.parsed_body.fetch("session_token")

    expect(lock_all!("  Front tablet missing  ")).to have_http_status(:ok), response.body
    body = response.parsed_body
    expect(body).to include("locked" => true, "already_locked" => false, "devices_count" => 2)
    expect(body.dig("company_lock", "state")).to eq("paused")
    expect(body.dig("company_lock", "manager_lock")).to include("reason" => "Front tablet missing", "locked_by" => be_present)

    event = lock_events.sole
    expect(event).to have_attributes(kind: "company_pause", scope: "company", trigger: "manager_lock", requires_manager: true,
      paused_until: nil, actor_user_id: admin.id, reason: "Front tablet missing", kiosk_device_id: nil)
    audit = TenantScope.with_company(company.id) { AuditLog.where(company_id: company.id, action: "timekeeping_kiosk#company_locked").sole }
    expect(audit).to have_attributes(user_id: admin.id, event_category: "security")
    expect(audit.metadata).to include("lock_event_id" => event.id, "devices_count" => 2, "closed_sessions_count" => 1,
      "reason" => "Front tablet missing")

    # The signed-in worker is out at once.
    post "/api/v1/kiosk/clock/in", params: { action_key: "after-lock" }.to_json, headers: {
      "CONTENT_TYPE" => "application/json", "X-Kiosk-Device-Token" => front[:token], "X-Kiosk-Session-Token" => session_token
    }
    expect(response).to have_http_status(:unauthorized)

    [ front, back ].each do |device|
      expect(lock_of(device)).to include("state" => "paused", "scope" => "company", "requires_manager" => true,
        "trigger" => "manager_lock", "paused_until" => nil)
      sign_in(device, "1102", "1357")
      expect(response).to have_http_status(:too_many_requests)
      expect(response.parsed_body).to include("code" => "kiosk_paused", "error" => "A manager locked this time clock.",
        "trigger" => "manager_lock", "requires_manager" => true)
      expect(response.parsed_body["error"]).not_to include("wrong PIN")
    end
    # A refused sign-in under a manager lock records no wrong PIN.
    expect(lock_events.count { |row| row.kind == "failure" }).to eq(0)
  end

  # A tablet paired after the device rows were locked is not in that list;
  # the session close is company-wide, so its worker is signed out too.
  it "signs out a session on a tablet the device lock did not see" do
    late = pair_kiosk!("Late")
    expect(sign_in(late, "1101", "2468")).to have_http_status(:created)
    session_token = response.parsed_body.fetch("session_token")
    allow(TimekeepingKioskDevice).to receive(:where).and_wrap_original do |original, *args, **kwargs|
      original.call(*args, **kwargs).where.not(id: late[:id])
    end
    expect(lock_all!("Late tablet")).to have_http_status(:ok), response.body
    RSpec::Mocks.space.proxy_for(TimekeepingKioskDevice).reset
    audit = TenantScope.with_company(company.id) { AuditLog.where(company_id: company.id, action: "timekeeping_kiosk#company_locked").sole }
    expect(audit.metadata).to include("devices_count" => 0, "closed_sessions_count" => 1)
    session = TenantScope.with_company(company.id) { TimekeepingKioskSession.where(company_id: company.id).sole }
    expect(session).to have_attributes(status: "revoked", ended_reason: "manager_lock", session_token_digest: nil)
    post "/api/v1/kiosk/clock/in", params: { action_key: "after-late-lock" }.to_json, headers: {
      "CONTENT_TYPE" => "application/json", "X-Kiosk-Device-Token" => late[:token], "X-Kiosk-Session-Token" => session_token
    }
    expect(response).to have_http_status(:unauthorized)
  end

  it "requires a reason, and a second tap changes nothing" do
    pair_kiosk!("Front")
    [ nil, "", "   ", 42 ].each do |reason|
      expect(lock_all!(reason)).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("reason_required")
    end
    expect(lock_all!("x" * 1001)).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["code"]).to eq("invalid_reason")
    expect(lock_events).to be_empty

    expect(lock_all!("Closing early")).to have_http_status(:ok)
    first_id = response.parsed_body.fetch("lock_event_id")
    expect(lock_all!("Again")).to have_http_status(:ok)
    expect(response.parsed_body).to include("already_locked" => true, "lock_event_id" => first_id)
    expect(lock_events.size).to eq(1)
  end

  it "only Unlock all lifts it; a device unlock does not" do
    device = pair_kiosk!("Front")
    lock_all!("Audit")
    post "/api/v1/admin/timekeeping_kiosks/#{device[:id]}/unlock", headers: admin_headers
    expect(response).to have_http_status(:ok)
    expect(lock_of(device)).to include("state" => "paused", "trigger" => "manager_lock")

    post "/api/v1/admin/timekeeping_kiosks/unlock_all", headers: admin_headers
    expect(response).to have_http_status(:ok)
    expect(lock_of(device)).to eq("state" => "open")
    unlock = lock_events.last
    expect(unlock).to have_attributes(kind: "unlock", scope: "company", actor_user_id: admin.id)
    expect(sign_in(device, "1101", "2468")).to have_http_status(:created)

    get "/api/v1/admin/timekeeping_kiosks", headers: admin_headers
    expect(response.parsed_body.fetch("company_lock")).not_to have_key("manager_lock")
  end

  it "stays out of the automatic wrong-PIN budgets" do
    device = pair_kiosk!("Front")
    lock_all!("Drill")
    post "/api/v1/admin/timekeeping_kiosks/unlock_all", headers: admin_headers
    get "/api/v1/admin/timekeeping_kiosks", headers: admin_headers
    expect(response.parsed_body.dig("company_lock", "pause_count_24h")).to eq(0)

    # The first company trip after a manager lock is still a timed pause,
    # not the manager-only repeat pause a second trip would be.
    seed_failures!(device, Timekeeping::KioskLockout::COMPANY_HOURLY_FAILURES - 1)
    miss(device)
    trip = lock_events.select { |row| row.kind == "company_pause" }.last
    expect(trip).to have_attributes(trigger: "hourly_company", requires_manager: false, actor_user_id: nil, reason: nil)
  end

  it "refuses staff without kiosk rights and View As sessions" do
    pair_kiosk!("Front")
    expect(lock_all!("Nope", user: viewer_user)).to have_http_status(:forbidden)

    # A support session can't lock kiosks: the support-session list refuses
    # lock_all before the action runs (the service's own read-only guard
    # stays behind it).
    allow(Current).to receive(:view_as_grant).and_return(instance_double(ViewAsGrant, company_id: company.id, company: company))
    expect(lock_all!("Impersonated")).to have_http_status(:forbidden)
    expect(response.parsed_body).to eq("error" => SupportSessionRefusal::KIOSK_MESSAGE, "code" => "impersonated")
    expect(lock_events).to be_empty
  end

  it "works while the kiosk switch is paused" do
    pair_kiosk!("Front")
    TenantScope.with_company(company.id) do
      open_switch = CompanyModuleSwitch.open.find_by!(company: company, key: Timekeeping::Kiosk::SWITCH_KEY)
      ModuleSwitch.turn_off!(company, Timekeeping::Kiosk::SWITCH_KEY, actor: admin, expected_id: open_switch.id, reason: "Pause")
    end
    expect(lock_all!("Paused site")).to have_http_status(:ok)
  end

  describe "the client portal" do
    def portal_user(level)
      create(:user, organization: organization, company: company, role: :client, client_access_level: level,
        email: "#{level}@lockall-client.example", clerk_id: "user_lockall_client_#{level}").tap do |user|
        CompanyAssignment.create!(user: user, company: company)
      end
    end

    def client_lock_all!(user, reason)
      post "/api/v1/client/timekeeping_kiosks/lock_all", params: { reason: reason }.to_json,
        headers: bearer(user.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true)
          .merge("X-Company-Id" => company.id.to_s, "CONTENT_TYPE" => "application/json")
      response
    end

    before do
      # Client managers reach Time through the phone clock switch (Timekeeping::ClientAccess).
      TenantScope.with_company(company.id) do
        unless ModuleSwitch.on?(company, Timekeeping::PhoneClock::SWITCH_KEY)
          ModuleSwitch.turn_on_for_demo!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: admin, expected_id: nil)
        end
      end
    end

    it "lets a client manager lock every time clock, naming them and the reason" do
      front = pair_kiosk!("Front")
      manager = portal_user("manager")

      expect(client_lock_all!(manager, "  Counter tablet missing  ")).to have_http_status(:ok), response.body
      expect(response.parsed_body).to include("locked" => true, "already_locked" => false, "devices_count" => 1)
      event = lock_events.sole
      expect(event).to have_attributes(trigger: "manager_lock", actor_user_id: manager.id, reason: "Counter tablet missing")
      expect(lock_of(front)).to include("state" => "paused", "scope" => "company", "trigger" => "manager_lock")
      audit = TenantScope.with_company(company.id) { AuditLog.where(company_id: company.id, action: "timekeeping_kiosk#company_locked").sole }
      expect(audit.user_id).to eq(manager.id)
    end

    it "refuses a client viewer" do
      front = pair_kiosk!("Front")
      expect(client_lock_all!(portal_user("viewer"), "Viewer tries")).to have_http_status(:forbidden)
      expect(lock_events).to be_empty
      expect(lock_of(front)).to eq("state" => "open")
    end
  end

  it "locks only its own company: another company's time clocks stay open" do
    other = create(:company,
      organization: organization,
      name: "Other Lock Demo Co",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "lock-all-kiosk-other",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "lock-all-kiosk-other" })
    other_site = TenantScope.with_company(other.id) do
      ModuleSwitch.turn_on_for_demo!(other, Timekeeping::Kiosk::SWITCH_KEY, actor: admin, expected_id: nil)
      Timekeeping::Assignments.new.create_site!(company: other, params: { name: "Other Clinic", code: "OTH" },
        authorize: ->(_locked) { admin })[:id]
    end
    mine = pair_kiosk!("Front")
    theirs = pair_kiosk!("Other Front", other_site, target: other)

    expect(lock_all!("Company A only")).to have_http_status(:ok)
    expect(lock_of(mine)).to include("state" => "paused", "trigger" => "manager_lock")
    expect(lock_of(theirs)).to eq("state" => "open")
    TenantScope.with_company(other.id) do
      expect(TimekeepingKioskLockEvent.where(company_id: other.id)).to be_empty
      expect(AuditLog.where(company_id: other.id, action: "timekeeping_kiosk#company_locked")).to be_empty
    end
  end

  describe "the database" do
    def insert_event!(**attributes)
      TenantScope.with_company(company.id) do
        TimekeepingKioskLockEvent.transaction(requires_new: true) do
          TimekeepingKioskLockEvent.insert!({ company_id: company.id, occurred_at: Time.current, created_at: Time.current }.merge(attributes))
        end
      end
    end

    let(:manager_lock) do
      { kind: "company_pause", scope: "company", trigger: "manager_lock", requires_manager: true, actor_user_id: admin.id,
        reason: "Missing tablet" }
    end

    it "refuses a manager lock without a manager or with a blank or overlong reason" do
      expect { insert_event!(**manager_lock, actor_user_id: nil) }.to raise_error(ActiveRecord::StatementInvalid, /check constraint/)
      [ nil, "", "   ", "x" * 1001 ].each do |reason|
        expect { insert_event!(**manager_lock, reason: reason) }.to raise_error(ActiveRecord::StatementInvalid, /check constraint/)
      end
      expect { insert_event!(**manager_lock, requires_manager: false, paused_until: 1.hour.from_now) }
        .to raise_error(ActiveRecord::StatementInvalid, /check constraint/)
      expect { insert_event!(**manager_lock) }.not_to raise_error
    end

    it "keeps every automatic row free of a manager and a reason" do
      device = pair_kiosk!("Front")
      expect { insert_event!(kind: "company_pause", scope: "company", trigger: "repeat_pause", requires_manager: true, actor_user_id: admin.id) }
        .to raise_error(ActiveRecord::StatementInvalid, /tk_kiosk_lock_events_actor_only_unlock_check/)
      expect { insert_event!(kind: "company_pause", scope: "company", trigger: "repeat_pause", requires_manager: true, reason: "Why") }
        .to raise_error(ActiveRecord::StatementInvalid, /tk_kiosk_lock_events_reason_check/)
      # Rows with no trigger at all, where a plain = comparison would be NULL and pass.
      expect { insert_event!(kind: "failure", scope: "device", kiosk_device_id: device[:id], reason: "Why") }
        .to raise_error(ActiveRecord::StatementInvalid, /tk_kiosk_lock_events_reason_check/)
      expect { insert_event!(kind: "failure", scope: "device", kiosk_device_id: device[:id], actor_user_id: admin.id) }
        .to raise_error(ActiveRecord::StatementInvalid, /tk_kiosk_lock_events_actor_only_unlock_check/)
      expect { insert_event!(kind: "unlock", scope: "company", actor_user_id: admin.id, reason: "Why") }
        .to raise_error(ActiveRecord::StatementInvalid, /tk_kiosk_lock_events_reason_check/)
      expect { insert_event!(kind: "device_pause", scope: "device", kiosk_device_id: device[:id], trigger: "manager_lock",
        requires_manager: true, actor_user_id: admin.id, reason: "Why") }
        .to raise_error(ActiveRecord::StatementInvalid, /check constraint/)
      # An unlock still needs its manager.
      expect { insert_event!(kind: "unlock", scope: "company") }
        .to raise_error(ActiveRecord::StatementInvalid, /tk_kiosk_lock_events_unlock_check/)
    end
  end
end
