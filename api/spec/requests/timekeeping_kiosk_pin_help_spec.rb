# frozen_string_literal: true

require "rails_helper"

# p3.04 (#877): a worker changes their own time clock PIN in the employee app;
# staff, and a time supervisor for their own review groups, see locked worker
# numbers, unlock one, or give a new PIN shown once. A kiosk-only worker can
# clock in right after that help. Nobody else's PIN or data is reachable, and
# no response or audit row carries a PIN. Companies default to PIN only
# (B2 #1031), so the number + PIN scenarios choose that mode first and the
# "PIN only" group covers the default.
RSpec.describe "Kiosk PIN changes and help", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let!(:company) do
    create(:company,
      organization: organization,
      name: "Pin Help Demo Co",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "pin-help-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "pin-help-demo" })
  end
  let!(:other_company) do
    create(:company,
      organization: organization,
      name: "Other Pin Demo Co",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "other-pin-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "other-pin-demo" })
  end

  let(:admin) { create(:user, role: :org_admin, organization: organization, company: company, name: "Rosa Admin", clerk_id: "user_pin_admin") }
  let(:accountant) { create(:user, role: :accountant, organization: organization, company: company, clerk_id: "user_pin_accountant") }
  let(:supervisor) do
    create(:user, role: :time_supervisor, organization: organization, company: company, name: "Sam Supervisor",
      email: "sam.pin@demo-clock.example", clerk_id: "user_pin_supervisor")
  end

  let(:employee_a) { create(:employee, company: company, department: nil, first_name: "Ana", last_name: "Cruz") }
  let(:employee_b) { create(:employee, company: company, department: nil, first_name: "Ben", last_name: "Santos") }
  # Kiosk-only: no employee app login at all.
  let(:employee_k) { create(:employee, company: company, department: nil, first_name: "Kai", last_name: "Reyes") }
  let(:employee_s) { create(:employee, company: company, department: nil, first_name: "Sam", last_name: "Supervisor") }
  let(:employee_other) { create(:employee, company: other_company, department: nil, first_name: "Olga", last_name: "Other") }

  let(:worker_a) do
    create(:user, role: :portal_employee, organization: organization, company: company, name: "Ana Cruz",
      email: "ana.pin@demo-clock.example", clerk_id: "user_pin_worker_a")
  end
  let(:worker_b) do
    create(:user, role: :portal_employee, organization: organization, company: company, name: "Ben Santos",
      email: "ben.pin@demo-clock.example", clerk_id: "user_pin_worker_b")
  end
  let!(:link_a) { EmployeeAccountLink.create!(user: worker_a, company: company, employee: employee_a, status: "active") }
  let!(:link_b) { EmployeeAccountLink.create!(user: worker_b, company: company, employee: employee_b, status: "active") }
  let!(:link_s) { EmployeeAccountLink.create!(user: supervisor, company: company, employee: employee_s, status: "active") }

  let(:start_time) { Time.find_zone("Pacific/Guam").local(2026, 12, 8, 9, 0, 0) }

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = %w[ana ben sam].map { |name| "#{name}.pin@demo-clock.example" }.join(",")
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

    auth = ->(_locked) { admin }
    TenantScope.with_company(company.id) do
      ModuleSwitch.turn_on_for_demo!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: admin, expected_id: nil)
      CompanyAssignment.create!(user: supervisor, company: company, granted_by: admin)
      CompanyWorkweek.create!(
        company: company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam",
        effective_on: Date.new(2026, 1, 1), source: "operator_confirmed", confirmation_status: "confirmed",
        confirmed_by: admin, confirmed_at: Time.current, notes: "Confirmed Sunday Guam workweek"
      )
      assignments = Timekeeping::Assignments.new
      @site = assignments.create_site!(company: company, params: { name: "Harbor Yard", code: "HY" }, authorize: auth)[:id]
      @north = assignments.create_review_group!(company: company, params: { name: "North", code: "N" }, authorize: auth)[:id]
      @south = assignments.create_review_group!(company: company, params: { name: "South", code: "S" }, authorize: auth)[:id]
      { employee_a => @north, employee_k => @north, employee_s => @north, employee_b => @south }.each do |employee, group|
        assignments.assign_worker!(company: company, employee_id: employee.id,
          params: { site_ids: [ @site ], primary_site_id: @site, review_group_id: group }, authorize: auth)
      end
      assignments.assign_reviewer!(company: company, review_group_id: @north, user_id: supervisor.id, authorize: auth)

      KioskSpecHelpers.use_worker_code_and_pin!(company, actor: admin)
      kiosk = Timekeeping::Kiosk.new
      { employee_a => [ "1101", "2468" ], employee_b => [ "1102", "1357" ], employee_k => [ "1103", "8642" ],
        employee_s => [ "1104", "9753" ] }.each do |employee, (code, pin)|
        kiosk.configure_worker_credential!(company: company, employee_id: employee.id, worker_code: code, pin: pin, authorize: auth)
      end
    end
    TenantScope.with_company(other_company.id) do
      ModuleSwitch.turn_on_for_demo!(other_company, Timekeeping::PhoneClock::SWITCH_KEY, actor: admin, expected_id: nil)
      auth = ->(_locked) { admin }
      KioskSpecHelpers.use_worker_code_and_pin!(other_company, actor: admin)
      other_site = Timekeeping::Assignments.new.create_site!(company: other_company, params: { name: "Other Yard", code: "OY" },
        authorize: auth)[:id]
      Timekeeping::Assignments.new.assign_worker!(company: other_company, employee_id: employee_other.id,
        params: { site_ids: [ other_site ], primary_site_id: other_site }, authorize: auth)
      Timekeeping::Kiosk.new.configure_worker_credential!(company: other_company, employee_id: employee_other.id,
        worker_code: "1101", pin: "5555", authorize: auth)
    end
  end

  def staff_headers(user = admin, target: company)
    bearer(user.clerk_id).merge("X-Company-Id" => target.id.to_s, "CONTENT_TYPE" => "application/json")
  end

  def worker_headers(user, link, **token)
    bearer(user.clerk_id, **token).merge("X-Employee-Link-Id" => link.id.to_s, "CONTENT_TYPE" => "application/json")
  end

  def change_pin(user, link, pin, confirmation = pin, **token)
    patch "/api/v1/employee/kiosk_pin", params: { pin: pin, pin_confirmation: confirmation }.to_json,
      headers: worker_headers(user, link, **token)
    response
  end

  def pair_kiosk!
    post "/api/v1/admin/timekeeping_kiosks", params: { site_id: @site, name: "Front tablet" }.to_json, headers: staff_headers
    expect(response).to have_http_status(:created), response.body
    post "/api/v1/kiosk/pair", params: { pairing_code: response.parsed_body.fetch("pairing_code") }.to_json,
      headers: { "CONTENT_TYPE" => "application/json" }
    expect(response).to have_http_status(:created), response.body
    response.parsed_body.fetch("device_token")
  end

  def kiosk_sign_in(device_token, code, pin)
    post "/api/v1/kiosk/sessions", params: { worker_code: code, pin: pin }.to_json,
      headers: { "CONTENT_TYPE" => "application/json", "X-Kiosk-Device-Token" => device_token }
    response
  end

  def lock_number!(device_token, code)
    Timekeeping::KioskLockout::CODE_LOCK_FAILURES.times { kiosk_sign_in(device_token, code, "0000") }
    expect(response).to have_http_status(:too_many_requests)
    expect(response.parsed_body.fetch("code")).to eq("pin_attempts_limited")
  end

  def kiosk_sign_in_pin(device_token, pin)
    post "/api/v1/kiosk/sessions", params: { pin: pin }.to_json,
      headers: { "CONTENT_TYPE" => "application/json", "X-Kiosk-Device-Token" => device_token }
    response
  end

  def clock_in(device_token, session, action_key)
    post "/api/v1/kiosk/clock/in",
      params: { action_key: action_key, assignment_version: session.parsed_body.dig("worker", "assignment_version") }.to_json,
      headers: { "CONTENT_TYPE" => "application/json", "X-Kiosk-Device-Token" => device_token,
                 "X-Kiosk-Session-Token" => session.parsed_body.fetch("session_token") }
    response
  end

  # Every credential gets a system PIN, then the company switches to PIN only.
  def switch_to_pin_only!
    TenantScope.with_company(company.id) do
      kiosk = Timekeeping::Kiosk.new
      kiosk.assign_all_worker_pins!(company: company, authorize: ->(_locked) { admin })
      kiosk.update_settings!(company: company, identification_mode: "pin_only", authorize: ->(_locked) { admin })
    end
  end

  def credential_for(employee)
    TenantScope.with_company(employee.company_id) { TimekeepingKioskWorkerCredential.find_by!(employee_id: employee.id) }
  end

  def audits(action)
    TenantScope.with_company(company.id) { AuditLog.where(company_id: company.id, action: action).order(:id).to_a }
  end

  def json_text
    response.body.to_s
  end

  # Nothing that could be a PIN or its stored verifier, ever.
  def expect_no_secrets!(*pins)
    expect(json_text).not_to include("scrypt$")
    expect(json_text).not_to match(/pin_verifier|pin_digest|pin_lookup/)
    # Auto-incremented employee_id values can coincide with a 4-digit test PIN.
    without_ids = json_text.gsub(/"employee_id"\s*:\s*"?\d+"?/, '"employee_id":"<id>"')
    pins.each { |pin| expect(without_ids).not_to include(pin) }
  end

  describe "a worker's own PIN in the employee app" do
    it "shows their own number and who set the PIN, and never the PIN" do
      get "/api/v1/employee/kiosk_pin", headers: worker_headers(worker_a, link_a)

      expect(response).to have_http_status(:ok)
      expect(response.headers["Cache-Control"]).to include("no-store")
      expect(response.parsed_body.fetch("kiosk_pin")).to include(
        "worker_code" => "1101", "set_by" => "staff", "locked_until" => nil, "can_change" => true
      )
      expect(response.parsed_body.fetch("kiosk_pin").keys).to contain_exactly(
        "worker_code", "set_by", "configured_at", "locked_until", "can_change",
        "can_generate", "identification_mode", "pin_length", "pin_max", "pin_self_set_pending"
      )
      expect_no_secrets!("2468")
    end

    it "changes the PIN after a recent sign-in check: the old PIN stops, the new one signs in, and the audit has no PIN" do
      device = pair_kiosk!
      change_pin(worker_a, link_a, "5821")

      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("kiosk_pin", "set_by")).to eq("you")
      expect_no_secrets!("5821", "2468")
      expect(credential_for(employee_a).configured_by_user_id).to eq(worker_a.id)

      expect(kiosk_sign_in(device, "1101", "2468")).to have_http_status(:unauthorized)
      expect(kiosk_sign_in(device, "1101", "5821")).to have_http_status(:created)

      audit = audits(Timekeeping::KioskPinHelp::SELF_CHANGE_ACTION).sole
      expect(audit.user_id).to eq(worker_a.id)
      expect(audit.event_category).to eq("security")
      expect(audit.metadata.to_json).not_to include("5821")
      expect(audit.metadata.keys).to contain_exactly(
        "credential_id", "employee_id", "clock_subject_id", "lock_event_ids",
        "closed_sessions_count", "identification_mode", "generation_mode", "record_changes"
      )
      expect(audit.metadata["record_changes"].sole).to include("record_type" => "TimekeepingKioskWorkerCredential", "redacted_fields" => include("pin_lookup_digest"))
    end

    it "asks for a recent sign-in check first and changes nothing without it" do
      before_verifier = credential_for(employee_a).pin_verifier
      change_pin(worker_a, link_a, "5821", fva: [ 60, -1 ])

      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.dig("clerk_error", "reason")).to eq("reverification-error")
      expect(credential_for(employee_a).pin_verifier).to eq(before_verifier)
    end

    it "refuses a malformed, mismatched or worker-number PIN without saving or echoing it, and allows a simple one" do
      before_verifier = credential_for(employee_a).pin_verifier
      {
        [ "12a4", "12a4" ] => "invalid_pin",
        [ "123", "123" ] => "invalid_pin",
        [ "5821", "5822" ] => "pin_confirmation_mismatch",
        [ "1101", "1101" ] => "pin_matches_worker_number"
      }.each do |(pin, confirmation), code|
        change_pin(worker_a, link_a, pin, confirmation)
        expect(response).to have_http_status(:unprocessable_entity), "#{pin}: #{response.body}"
        expect(response.parsed_body.fetch("code")).to eq(code)
        expect(json_text).not_to include(pin) unless pin == "1101"
      end
      expect(credential_for(employee_a).pin_verifier).to eq(before_verifier)
      expect(audits(Timekeeping::KioskPinHelp::SELF_CHANGE_ACTION)).to be_empty

      # Simple PINs are the worker's choice; the kiosk's wrong-PIN lockout limits guessing.
      expect(change_pin(worker_a, link_a, "1234")).to have_http_status(:ok)
    end

    it "allows five changes a day, then waits until the oldest is a day old" do
      %w[5821 6932 7043 8154 9265].each { |pin| expect(change_pin(worker_a, link_a, pin)).to have_http_status(:ok) }

      change_pin(worker_a, link_a, "3176")
      expect(response).to have_http_status(:too_many_requests)
      expect(response.parsed_body.fetch("code")).to eq("pin_change_limited")
      expect(response.headers["Retry-After"].to_i).to be_between(1, 24.hours.to_i)

      travel 24.hours + 1.second
      expect(change_pin(worker_a, link_a, "3176")).to have_http_status(:ok)
    end

    it "shows a locked number and unlocks it with the change, so the worker can sign in at once" do
      device = pair_kiosk!
      lock_number!(device, "1101")

      get "/api/v1/employee/kiosk_pin", headers: worker_headers(worker_a, link_a)
      expect(response.parsed_body.dig("kiosk_pin", "locked_until")).to be_present

      expect(change_pin(worker_a, link_a, "5821")).to have_http_status(:ok)
      expect(response.parsed_body.dig("kiosk_pin", "locked_until")).to be_nil
      expect(kiosk_sign_in(device, "1101", "5821")).to have_http_status(:created)
      expect(audits(Timekeeping::KioskPinHelp::SELF_CHANGE_ACTION).sole.metadata["lock_event_ids"]).to be_present
    end

    it "changes only the signed-in worker's own PIN, whatever ids the body carries" do
      before_b = credential_for(employee_b).pin_verifier
      patch "/api/v1/employee/kiosk_pin",
        params: { pin: "5821", pin_confirmation: "5821", employee_id: employee_b.id, credential_id: credential_for(employee_b).id }.to_json,
        headers: worker_headers(worker_a, link_a)

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("kiosk_pin", "worker_code")).to eq("1101")
      expect(credential_for(employee_b).pin_verifier).to eq(before_b)
    end

    it "refuses another worker's link, a worker with no number, and a switched-off clock with a bare 404" do
      get "/api/v1/employee/kiosk_pin", headers: worker_headers(worker_a, link_b)
      expect(response).to have_http_status(:not_found)
      expect(change_pin(worker_a, link_b, "5821")).to have_http_status(:not_found)
      expect(response.body).to be_empty

      TenantScope.with_company(company.id) do
        Timekeeping::Kiosk.new.disable_worker_credential!(company: company, employee_id: employee_b.id, authorize: ->(_l) { admin })
      end
      get "/api/v1/employee/kiosk_pin", headers: worker_headers(worker_b, link_b)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("kiosk_pin")).to be_nil
      expect(change_pin(worker_b, link_b, "5821")).to have_http_status(:not_found)

      TenantScope.with_company(company.id) do
        open_id = CompanyModuleSwitch.open.find_by!(company_id: company.id, key: Timekeeping::PhoneClock::SWITCH_KEY).id
        ModuleSwitch.turn_off!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: admin, expected_id: open_id, reason: "Spec pause")
      end
      get "/api/v1/employee/kiosk_pin", headers: worker_headers(worker_a, link_a)
      expect(response).to have_http_status(:not_found)
      expect(change_pin(worker_a, link_a, "5821")).to have_http_status(:not_found)
    end

    it "refuses a fenced session under the lock and changes nothing" do
      before_verifier = credential_for(employee_a).pin_verifier
      allow(EmployeeLinks::SessionFence).to receive(:fenced_for_locked_user?).and_return(true)

      change_pin(worker_a, link_a, "5821")
      expect(response).to have_http_status(:unauthorized)
      expect(response.parsed_body).to eq(EmployeeLinks::SessionFence::SIGN_IN_AGAIN.as_json)
      expect(credential_for(employee_a).pin_verifier).to eq(before_verifier)
    end

    it "refuses a staff 'sign in as' session" do
      get "/api/v1/employee/kiosk_pin", headers: worker_headers(worker_a, link_a, act: { sub: admin.clerk_id })
      expect(response).to have_http_status(:not_found)
    end
  end

  describe "staff help" do
    it "lists every active kiosk worker with locked numbers first, and no PIN or pay data" do
      device = pair_kiosk!
      lock_number!(device, "1103")

      get "/api/v1/admin/timekeeping_kiosk_pins", headers: staff_headers
      expect(response).to have_http_status(:ok), response.body
      expect(response.headers["Cache-Control"]).to include("no-store")
      body = response.parsed_body
      expect(body).to include("scope" => "company", "module_open" => true, "can_reset" => true, "locked_count" => 1)
      expect(body.fetch("workers").first).to include("full_name" => "Kai Reyes", "worker_code" => "1103")
      expect(body.fetch("workers").first.fetch("locked_until")).to be_present
      expect(body.fetch("workers").map { |row| row.fetch("worker_code") }).to contain_exactly("1101", "1102", "1103", "1104")
      expect(body.fetch("workers").flat_map(&:keys).uniq).to contain_exactly(
        "employee_id", "full_name", "worker_code", "pin_self_set_pending", "locked_until"
      )
      expect_no_secrets!("2468", "1357", "8642", "9753")
    end

    it "unlocks a locked number so the worker signs in with the PIN they have" do
      device = pair_kiosk!
      lock_number!(device, "1103")

      post "/api/v1/admin/timekeeping_kiosk_pins/workers/#{employee_k.id}/unlock", headers: staff_headers
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("worker", "locked_until")).to be_nil
      expect(kiosk_sign_in(device, "1103", "8642")).to have_http_status(:created)
      expect(audits("timekeeping_kiosk#worker_code_unlocked").sole.metadata).to include("actor_scope" => "staff")
    end

    it "also clears a retired per-credential lock, so the worker signs in at once" do
      device = pair_kiosk!
      TenantScope.with_company(company.id) do
        credential_for(employee_k).update_columns(failed_attempts: 5, failed_window_started_at: 2.minutes.ago, locked_until: 10.minutes.from_now)
      end
      expect(kiosk_sign_in(device, "1103", "8642")).to have_http_status(:too_many_requests)

      get "/api/v1/admin/timekeeping_kiosk_pins", headers: staff_headers
      expect(response.parsed_body.fetch("workers").first).to include("full_name" => "Kai Reyes")
      expect(response.parsed_body.fetch("workers").first.fetch("locked_until")).to be_present

      post "/api/v1/admin/timekeeping_kiosk_pins/workers/#{employee_k.id}/unlock", headers: staff_headers
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("worker", "locked_until")).to be_nil
      expect(credential_for(employee_k)).to have_attributes(failed_attempts: 0, failed_window_started_at: nil, locked_until: nil)
      expect(kiosk_sign_in(device, "1103", "8642")).to have_http_status(:created)
    end

    it "gives a kiosk-only worker a new PIN shown once; they clock in with it straight away" do
      device = pair_kiosk!
      lock_number!(device, "1103")

      post "/api/v1/admin/timekeeping_kiosk_pins/workers/#{employee_k.id}/reset", headers: staff_headers
      expect(response).to have_http_status(:ok), response.body
      expect(response.headers["Cache-Control"]).to include("no-store")
      pin = response.parsed_body.fetch("pin")
      expect(pin).to match(/\A\d{6}\z/)
      expect(Timekeeping::KioskPinPolicy.simple?(pin)).to be(false)
      expect(response.parsed_body.dig("worker", "locked_until")).to be_nil

      get "/api/v1/admin/timekeeping_kiosk_pins", headers: staff_headers
      expect_no_secrets!(pin)

      expect(kiosk_sign_in(device, "1103", "8642")).to have_http_status(:unauthorized)
      session = kiosk_sign_in(device, "1103", pin)
      expect(session).to have_http_status(:created), session.body
      post "/api/v1/kiosk/clock/in",
        params: { action_key: "kai-in-1", assignment_version: session.parsed_body.dig("worker", "assignment_version") }.to_json,
        headers: { "CONTENT_TYPE" => "application/json", "X-Kiosk-Device-Token" => device,
                   "X-Kiosk-Session-Token" => session.parsed_body.fetch("session_token") }
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body.dig("shift", "status")).to eq("working")

      audit = audits(Timekeeping::KioskPinHelp::RESET_ACTION).sole
      expect(audit.user_id).to eq(admin.id)
      expect(audit.metadata).to include("actor_scope" => "staff")
      expect(audit.metadata.to_json).not_to include(pin)
    end

    it "ends the worker's open kiosk session on reset" do
      device = pair_kiosk!
      session_token = kiosk_sign_in(device, "1101", "2468").parsed_body.fetch("session_token")

      post "/api/v1/admin/timekeeping_kiosk_pins/workers/#{employee_a.id}/reset", headers: staff_headers
      expect(response).to have_http_status(:ok)
      expect(audits(Timekeeping::KioskPinHelp::RESET_ACTION).sole.metadata["closed_sessions_count"]).to eq(1)

      post "/api/v1/kiosk/clock/in", params: { action_key: "ana-in-1" }.to_json,
        headers: { "CONTENT_TYPE" => "application/json", "X-Kiosk-Device-Token" => device, "X-Kiosk-Session-Token" => session_token }
      expect(response).to have_http_status(:unauthorized)
    end

    it "refuses staff without client administration, another company's worker, and its own PIN" do
      get "/api/v1/admin/timekeeping_kiosk_pins", headers: staff_headers(accountant)
      expect(response).to have_http_status(:forbidden)
      post "/api/v1/admin/timekeeping_kiosk_pins/workers/#{employee_k.id}/reset", headers: staff_headers(accountant)
      expect(response).to have_http_status(:forbidden)

      before_other = credential_for(employee_other).pin_verifier
      post "/api/v1/admin/timekeeping_kiosk_pins/workers/#{employee_other.id}/reset", headers: staff_headers
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body).to eq("code" => "worker_not_found", "error" => "Worker not found.")
      expect(credential_for(employee_other).pin_verifier).to eq(before_other)

      # Staff who also work here change their own PIN as a worker, never here.
      employee_admin = create(:employee, company: company, department: nil, first_name: "Rosa", last_name: "Admin")
      EmployeeAccountLink.create!(user: admin, company: company, employee: employee_admin, status: "active")
      TenantScope.with_company(company.id) do
        auth = ->(_locked) { admin }
        Timekeeping::Assignments.new.assign_worker!(company: company, employee_id: employee_admin.id,
          params: { site_ids: [ @site ], primary_site_id: @site }, authorize: auth)
        Timekeeping::Kiosk.new.configure_worker_credential!(company: company, employee_id: employee_admin.id,
          worker_code: "1105", pin: "4826", authorize: auth)
      end
      get "/api/v1/admin/timekeeping_kiosk_pins", headers: staff_headers
      expect(response.parsed_body.fetch("workers").map { |row| row.fetch("worker_code") }).not_to include("1105")
      post "/api/v1/admin/timekeeping_kiosk_pins/workers/#{employee_admin.id}/reset", headers: staff_headers
      expect(response).to have_http_status(:not_found)
      expect(audits(Timekeeping::KioskPinHelp::RESET_ACTION)).to be_empty
    end
  end

  # A support session only looks: a PIN is the worker's sign-in at the
  # kiosk. The unlock and reset beside this one show a normal session works.
  it "refuses unlock and a new PIN under Sign in as, and changes nothing" do
    device = pair_kiosk!
    lock_number!(device, "1103")
    before_credential = credential_for(employee_k).attributes.slice("pin_verifier", "locked_until", "failed_attempts")
    sign_in_as = { act: { "sub" => "user_pin_support" } }

    headers = bearer(admin.clerk_id, **sign_in_as).merge("X-Company-Id" => company.id.to_s, "CONTENT_TYPE" => "application/json")
    %w[unlock reset].each do |operation|
      post "/api/v1/admin/timekeeping_kiosk_pins/workers/#{employee_k.id}/#{operation}", headers: headers
      expect(response).to have_http_status(:forbidden), response.body
      expect(response.parsed_body).to eq("error" => SupportSessionRefusal::KIOSK_MESSAGE, "code" => "impersonated")
    end
    # Looking still works.
    get "/api/v1/admin/timekeeping_kiosk_pins", headers: headers
    expect(response).to have_http_status(:ok), response.body
    # A supervisor's workspace already refuses Sign in as as a whole.
    post "/api/v1/supervisor/kiosk_pins/workers/#{employee_k.id}/reset",
      headers: bearer(supervisor.clerk_id, **sign_in_as).merge("X-Company-Id" => company.id.to_s, "CONTENT_TYPE" => "application/json")
    expect(response).to have_http_status(:forbidden)

    expect(credential_for(employee_k).attributes.slice("pin_verifier", "locked_until", "failed_attempts")).to eq(before_credential)
    expect(audits(Timekeeping::KioskPinHelp::RESET_ACTION)).to be_empty
    expect(audits("timekeeping_kiosk#worker_code_unlocked")).to be_empty
    expect(kiosk_sign_in(device, "1103", "8642")).to have_http_status(:too_many_requests)
  end

  describe "time supervisor help" do
    def sup_headers(target: company)
      staff_headers(supervisor, target: target)
    end

    it "lists only workers in its own review groups, never itself, with no PIN or pay data" do
      get "/api/v1/supervisor/kiosk_pins", headers: sup_headers
      expect(response).to have_http_status(:ok), response.body
      expect(response.headers["Cache-Control"]).to include("no-store")
      body = response.parsed_body
      expect(body).to include("scope" => "review_groups", "review_groups_assigned" => true)
      expect(body.fetch("workers").map { |row| row.fetch("full_name") }).to contain_exactly("Ana Cruz", "Kai Reyes")
      expect(json_text).not_to match(/pay_rate|wage|salary|ssn|bank/i)
      expect_no_secrets!("2468", "8642")
    end

    it "recovers a locked kiosk-only worker in its group, who then clocks in" do
      device = pair_kiosk!
      lock_number!(device, "1103")

      get "/api/v1/supervisor/kiosk_pins", headers: sup_headers
      expect(response.parsed_body.fetch("locked_count")).to eq(1)

      post "/api/v1/supervisor/kiosk_pins/workers/#{employee_k.id}/reset", headers: sup_headers
      expect(response).to have_http_status(:ok), response.body
      pin = response.parsed_body.fetch("pin")

      session = kiosk_sign_in(device, "1103", pin)
      expect(session).to have_http_status(:created), session.body
      post "/api/v1/kiosk/clock/in",
        params: { action_key: "kai-sup-in", assignment_version: session.parsed_body.dig("worker", "assignment_version") }.to_json,
        headers: { "CONTENT_TYPE" => "application/json", "X-Kiosk-Device-Token" => device,
                   "X-Kiosk-Session-Token" => session.parsed_body.fetch("session_token") }
      expect(response).to have_http_status(:created), response.body

      audit = audits(Timekeeping::KioskPinHelp::RESET_ACTION).sole
      expect(audit.user_id).to eq(supervisor.id)
      expect(audit.metadata).to include("actor_scope" => "supervisor")
    end

    it "unlocks a worker in its group" do
      device = pair_kiosk!
      lock_number!(device, "1101")

      post "/api/v1/supervisor/kiosk_pins/workers/#{employee_a.id}/unlock", headers: sup_headers
      expect(response).to have_http_status(:ok), response.body
      expect(kiosk_sign_in(device, "1101", "2468")).to have_http_status(:created)
    end

    it "gets the same not-found answer for another group, itself, another company and a missing worker" do
      untouched = [ employee_b, employee_s, employee_other ].to_h { |employee| [ employee, credential_for(employee).pin_verifier ] }
      [ employee_b.id, employee_s.id, employee_other.id, 999_999_999 ].each do |employee_id|
        %w[reset unlock].each do |action|
          post "/api/v1/supervisor/kiosk_pins/workers/#{employee_id}/#{action}", headers: sup_headers
          expect(response).to have_http_status(:not_found), "#{action} #{employee_id}: #{response.body}"
          expect(response.parsed_body).to eq("code" => "worker_not_found", "error" => "Worker not found.")
        end
      end
      untouched.each { |employee, verifier| expect(credential_for(employee).pin_verifier).to eq(verifier) }
      expect(audits(Timekeeping::KioskPinHelp::RESET_ACTION)).to be_empty
    end

    it "is refused in a company it isn't assigned to and in the staff namespace" do
      get "/api/v1/supervisor/kiosk_pins", headers: sup_headers(target: other_company)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.fetch("code")).to eq("company_context_unavailable")

      post "/api/v1/admin/timekeeping_kiosk_pins/workers/#{employee_b.id}/reset", headers: sup_headers
      expect(response).to have_http_status(:forbidden)
    end

    it "lists nobody without a review group, and loses access as soon as its group is removed" do
      TenantScope.with_company(company.id) do
        Timekeeping::Assignments.new.revoke_reviewer!(company: company, review_group_id: @north, user_id: supervisor.id,
          authorize: ->(_locked) { admin })
      end

      get "/api/v1/supervisor/kiosk_pins", headers: sup_headers
      expect(response.parsed_body).to include("review_groups_assigned" => false, "workers" => [])
      post "/api/v1/supervisor/kiosk_pins/workers/#{employee_k.id}/reset", headers: sup_headers
      expect(response).to have_http_status(:not_found)
    end

    it "is refused once its company assignment ends" do
      CompanyAssignment.where(user: supervisor, company: company).update_all(expires_at: 1.minute.ago)
      post "/api/v1/supervisor/kiosk_pins/workers/#{employee_k.id}/reset", headers: sup_headers
      expect(response).to have_http_status(:forbidden)
    end
  end

  describe "in PIN-only mode (the B2 default)" do
    before { switch_to_pin_only! }

    def reset_for(user, employee, namespace)
      post "/api/v1/#{namespace}/workers/#{employee.id}/reset", headers: staff_headers(user)
      response
    end

    def custom_reset(user, employee, pin, namespace: "admin/timekeeping_kiosk_pins")
      post "/api/v1/#{namespace}/workers/#{employee.id}/reset", params: { mode: "custom", pin: pin }.to_json,
        headers: staff_headers(user)
      response
    end

    def pin_digest_of(employee) = credential_for(employee).pin_lookup_digest

    it "spends a custom reset from the same typed-PIN budget as Site kiosks, for staff and supervisors" do
      limiter = Timekeeping::KioskTypedPinLimiter
      stub_const("#{limiter}::NORMAL", {
        "user" => { "minute" => 2, "hour" => 1_000, "day" => 1_000 },
        "company" => { "minute" => 1_000, "hour" => 1_000, "day" => 1_000 }
      })
      post "/api/v1/admin/timekeeping_kiosks/workers/#{employee_k.id}/pin/check", params: { pin: "582039" }.to_json,
        headers: staff_headers
      expect(response).to have_http_status(:ok), response.body
      expect(custom_reset(admin, employee_k, "582047")).to have_http_status(:ok), response.body

      before_b = pin_digest_of(employee_b)
      expect(custom_reset(admin, employee_b, "582053")).to have_http_status(:too_many_requests)
      expect(response.parsed_body).to eq("code" => "pin_check_rate_limited", "error" => "Too many PIN checks. Wait a minute, then try again.")
      expect(pin_digest_of(employee_b)).to eq(before_b)
      # A generated reset types no PIN: it spends from the generate budget, not the typed minute.
      expect(reset_for(admin, employee_k, "admin/timekeeping_kiosk_pins")).to have_http_status(:ok)

      # A supervisor's custom resets count against its own budget.
      expect(custom_reset(supervisor, employee_k, "582061", namespace: "supervisor/kiosk_pins")).to have_http_status(:ok), response.body
      expect(custom_reset(supervisor, employee_k, "582079", namespace: "supervisor/kiosk_pins")).to have_http_status(:ok)
      expect(custom_reset(supervisor, employee_k, "582083", namespace: "supervisor/kiosk_pins")).to have_http_status(:too_many_requests)
      expect(audits(limiter::LIMITED_ACTION).map { |row| [ row.user_id, row.metadata["endpoint"] ] })
        .to eq([ [ admin.id, "pin_help_reset" ], [ supervisor.id, "pin_help_reset" ] ])
    end

    it "spends nothing from the typed-PIN budget on a reset refused under Sign in as" do
      limiter = Timekeeping::KioskTypedPinLimiter
      stub_const("#{limiter}::NORMAL", {
        "user" => { "minute" => 1, "hour" => 1_000, "day" => 1_000 },
        "company" => { "minute" => 1_000, "hour" => 1_000, "day" => 1_000 }
      })
      before_k = pin_digest_of(employee_k)
      sign_in_as = bearer(admin.clerk_id, act: { "sub" => "user_pin_support" })
        .merge("X-Company-Id" => company.id.to_s, "CONTENT_TYPE" => "application/json")
      3.times do |attempt|
        post "/api/v1/admin/timekeeping_kiosk_pins/workers/#{employee_k.id}/reset",
          params: { mode: "custom", pin: "58210#{attempt}" }.to_json, headers: sign_in_as
        expect(response.parsed_body).to eq("error" => SupportSessionRefusal::KIOSK_MESSAGE, "code" => "impersonated")
      end
      expect(pin_digest_of(employee_k)).to eq(before_k)
      expect(audits(limiter::LIMITED_ACTION)).to be_empty

      # The one typed PIN this minute is still there for the same person's own session.
      expect(custom_reset(admin, employee_k, "582113")).to have_http_status(:ok), response.body
    end

    it "spends a generated reset from the generate budget, so repeated draws can't map the PINs in use" do
      limiter = Timekeeping::KioskTypedPinLimiter
      stub_const("#{limiter}::GENERATE_NORMAL", {
        "user" => { "hour" => 1, "day" => 1_000 }, "company" => { "hour" => 1_000, "day" => 1_000 }
      })
      expect(reset_for(supervisor, employee_k, "supervisor/kiosk_pins")).to have_http_status(:ok), response.body
      before_k = pin_digest_of(employee_k)
      expect(reset_for(supervisor, employee_k, "supervisor/kiosk_pins")).to have_http_status(:too_many_requests)
      expect(response.parsed_body).to eq("code" => "pin_check_rate_limited",
        "error" => "Too many new PINs this hour. Try again later, or use Give PINs.")
      expect(pin_digest_of(employee_k)).to eq(before_k)
      expect(audits(limiter::LIMITED_ACTION).map { |row| row.metadata.slice("kind", "endpoint", "limit_window") })
        .to eq([ { "kind" => "generate", "endpoint" => "pin_help_reset", "limit_window" => "hour" } ])
    end

    it "reads a worker's own current PIN as unavailable on a custom reset, so nobody learns whose PIN it is" do
      expect(custom_reset(supervisor, employee_k, "582039", namespace: "supervisor/kiosk_pins")).to have_http_status(:ok)
      own = custom_reset(supervisor, employee_k, "582039", namespace: "supervisor/kiosk_pins")
      own_body = own.parsed_body
      expect(own).to have_http_status(:unprocessable_entity)
      other = custom_reset(supervisor, employee_a, "582039", namespace: "supervisor/kiosk_pins")
      expect(other).to have_http_status(:unprocessable_entity)
      expect([ own_body, other.parsed_body ].uniq)
        .to eq([ { "code" => "pin_unavailable", "error" => Timekeeping::Kiosk::PIN_UNAVAILABLE_MESSAGE } ])
      # Neither refusal changed anything or wrote a reset row.
      expect(audits(Timekeeping::KioskPinHelp::RESET_ACTION).size).to eq(1)
    end

    it "lets staff give a kiosk-only worker a system PIN that signs in on its own and clocks in" do
      device = pair_kiosk!
      before_other = credential_for(employee_other).pin_verifier
      old_digest = credential_for(employee_k).pin_lookup_digest
      expect(old_digest).to be_present

      get "/api/v1/admin/timekeeping_kiosk_pins", headers: staff_headers
      expect(response.parsed_body).to include("identification_mode" => "pin_only", "can_reset" => true)

      expect(reset_for(admin, employee_k, "admin/timekeeping_kiosk_pins")).to have_http_status(:ok), response.body
      expect(response.headers["Cache-Control"]).to include("no-store")
      expect(response.headers["Pragma"]).to eq("no-cache")
      pin = response.parsed_body.fetch("pin")
      expect(pin).to match(/\A\d{6}\z/)
      expect(credential_for(employee_k).pin_lookup_digest).to be_present.and(satisfy { |digest| digest != old_digest })

      get "/api/v1/admin/timekeeping_kiosk_pins", headers: staff_headers
      expect_no_secrets!(pin)

      session = kiosk_sign_in_pin(device, pin)
      expect(session).to have_http_status(:created), session.body
      expect(session.parsed_body.dig("worker", "assignment_version")).to be_present
      expect(clock_in(device, session, "kai-pin-only-in")).to have_http_status(:created)
      expect(response.parsed_body.dig("shift", "status")).to eq("working")

      audit = audits(Timekeeping::KioskPinHelp::RESET_ACTION).sole
      expect(audit.user_id).to eq(admin.id)
      expect(audit.metadata).to include("actor_scope" => "staff", "identification_mode" => "pin_only")
      expect(audit.metadata.to_json).not_to include(pin)
      expect(credential_for(employee_other).pin_verifier).to eq(before_other)
    end

    it "lets a company-scoped time supervisor do the same for its own group, and nobody else's" do
      device = pair_kiosk!
      untouched = [ employee_b, employee_s, employee_other ].to_h { |employee| [ employee, credential_for(employee).pin_lookup_digest ] }

      expect(reset_for(supervisor, employee_k, "supervisor/kiosk_pins")).to have_http_status(:ok), response.body
      pin = response.parsed_body.fetch("pin")
      expect(pin).to match(/\A\d{6}\z/)
      get "/api/v1/supervisor/kiosk_pins", headers: staff_headers(supervisor)
      expect_no_secrets!(pin)

      session = kiosk_sign_in_pin(device, pin)
      expect(session).to have_http_status(:created), session.body
      expect(clock_in(device, session, "kai-sup-pin-only-in")).to have_http_status(:created)
      expect(audits(Timekeeping::KioskPinHelp::RESET_ACTION).sole.metadata).to include("actor_scope" => "supervisor")

      [ employee_b, employee_s, employee_other ].each do |employee|
        reset_for(supervisor, employee, "supervisor/kiosk_pins")
        expect(response).to have_http_status(:not_found)
        expect(response.parsed_body).to eq("code" => "worker_not_found", "error" => "Worker not found.")
      end
      untouched.each { |employee, digest| expect(credential_for(employee).pin_lookup_digest).to eq(digest) }
      expect(audits(Timekeeping::KioskPinHelp::RESET_ACTION).size).to eq(1)
    end

    it "ends the worker's open session and refuses a reset's PIN for anyone outside the company" do
      device = pair_kiosk!
      old_pin = nil
      TenantScope.with_company(company.id) do
        old_pin = Timekeeping::Kiosk.new.assign_worker_pin!(company: company, employee_id: employee_a.id, authorize: ->(_l) { admin }).fetch(:pin)
      end
      session_token = kiosk_sign_in_pin(device, old_pin).parsed_body.fetch("session_token")

      expect(reset_for(admin, employee_a, "admin/timekeeping_kiosk_pins")).to have_http_status(:ok)
      expect(audits(Timekeeping::KioskPinHelp::RESET_ACTION).sole.metadata["closed_sessions_count"]).to eq(1)
      expect(kiosk_sign_in_pin(device, old_pin)).to have_http_status(:unauthorized)
      post "/api/v1/kiosk/clock/in", params: { action_key: "ana-pin-only-in" }.to_json,
        headers: { "CONTENT_TYPE" => "application/json", "X-Kiosk-Device-Token" => device, "X-Kiosk-Session-Token" => session_token }
      expect(response).to have_http_status(:unauthorized)

      expect(reset_for(admin, employee_other, "admin/timekeeping_kiosk_pins")).to have_http_status(:not_found)
    end

    it "still surfaces a paused time clock to staff and supervisors, with who must unlock it" do
      device = pair_kiosk!
      device_id = TenantScope.with_company(company.id) { TimekeepingKioskDevice.sole.id }
      TenantScope.with_company(company.id) do
        TimekeepingKioskLockEvent.create!(company_id: company.id, kiosk_device_id: device_id, kind: "device_pause", scope: "device",
          trigger: "hourly_device", requires_manager: false, paused_until: 15.minutes.from_now, occurred_at: Time.current)
      end
      expect(kiosk_sign_in_pin(device, "000000")).to have_http_status(:too_many_requests)

      [ [ "/api/v1/admin/timekeeping_kiosk_pins", staff_headers ], [ "/api/v1/supervisor/kiosk_pins", staff_headers(supervisor) ] ].each do |path, headers|
        get path, headers: headers
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body).to include("identification_mode" => "pin_only", "locked_count" => 0)
        expect(response.parsed_body.fetch("kiosk_pauses")).to eq(
          "company_paused" => false, "paused_device_count" => 1, "requires_manager" => false, "manager_locked" => false
        )
        expect(json_text).not_to include("Front tablet")
      end

      TenantScope.with_company(company.id) do
        TimekeepingKioskLockEvent.create!(company_id: company.id, kind: "company_pause", scope: "company", trigger: "daily_company",
          requires_manager: true, occurred_at: Time.current)
      end
      get "/api/v1/supervisor/kiosk_pins", headers: staff_headers(supervisor)
      expect(response.parsed_body.fetch("kiosk_pauses")).to include("company_paused" => true, "requires_manager" => true)
    end

    it "reports a manager's Lock all on its own, never as a wrong-PIN pause (AP-2)" do
      pair_kiosk!
      TenantScope.with_company(company.id) do
        TimekeepingKioskLockEvent.create!(company_id: company.id, kind: "company_pause", scope: "company", trigger: "manager_lock",
          requires_manager: true, actor_user_id: admin.id, reason: "Tablet is missing", occurred_at: Time.current)
      end
      get "/api/v1/admin/timekeeping_kiosk_pins", headers: staff_headers
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("kiosk_pauses")).to eq(
        "company_paused" => false, "paused_device_count" => 0, "requires_manager" => false, "manager_locked" => true
      )
    end

    it "reports no pause when every time clock is open" do
      get "/api/v1/admin/timekeeping_kiosk_pins", headers: staff_headers
      expect(response.parsed_body.fetch("kiosk_pauses")).to eq(
        "company_paused" => false, "paused_device_count" => 0, "requires_manager" => false, "manager_locked" => false
      )
    end

    it "won't let a worker whose PIN an AIRE worker also knows choose that same PIN again" do
      TenantScope.with_company(company.id) do
        credential_for(employee_a).update!(
          pin_verifier: Timekeeping::KioskPinVerifier.hash_pin("582039"),
          pin_lookup_digest: Timekeeping::KioskPinLookup.compute("582039", company_id: company.id),
          pin_lookup_key_version: Timekeeping::KioskLookupKey::CURRENT_VERSION,
          configured_at: 1.minute.ago
        )
        AuditLog.record!(user: admin, company_id: company.id, action: Timekeeping::KioskLegacyPins::CONFLICT_ACTION,
          record_type: "TimekeepingKioskWorkerCredential", record_id: credential_for(employee_a).id, event_category: "security",
          metadata: { credential_id: credential_for(employee_a).id, legacy_pin_id: 0 })
      end
      expect(Timekeeping::KioskLegacyPins.replacement_needed?(credential_for(employee_a))).to be(true)

      change_pin(worker_a, link_a, "582039")
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to eq("code" => "pin_unavailable", "error" => "That PIN can't be used. Pick a different one.")
      expect(Timekeeping::KioskLegacyPins.replacement_needed?(credential_for(employee_a))).to be(true)

      travel 1.second
      change_pin(worker_a, link_a, "739184")
      expect(response).to have_http_status(:ok), response.body
      expect(Timekeeping::KioskLegacyPins.replacement_needed?(credential_for(employee_a))).to be(false)
    end

    it "lets a worker choose a PIN of 6 to 8 digits or generate one in PIN-only mode, with neutral errors and a 5/day cap" do
      other_pin = TenantScope.with_company(company.id) do
        pin = Timekeeping::KioskPinLookup.generate!(company_id: company.id)
        credential_for(employee_b).update!(
          pin_verifier: Timekeeping::KioskPinVerifier.hash_pin(pin),
          pin_lookup_digest: Timekeeping::KioskPinLookup.compute(pin, company_id: company.id),
          pin_lookup_key_version: Timekeeping::KioskLookupKey::CURRENT_VERSION
        )
        pin
      end

      get "/api/v1/employee/kiosk_pin", headers: worker_headers(worker_a, link_a)
      expect(response).to have_http_status(:ok)
      expect(response.headers["Cache-Control"]).to include("no-store")
      expect(response.parsed_body.fetch("kiosk_pin")).to include(
        "can_change" => true,
        "can_generate" => true,
        "identification_mode" => "pin_only",
        "pin_length" => 6,
        "pin_max" => 8,
        "pin_self_set_pending" => false
      )

      # Format errors follow the company minimum (6 here) in PIN-only mode.
      change_pin(worker_a, link_a, "5821")
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to eq("code" => "invalid_pin", "error" => "PIN must be 6 to 8 digits.")

      # A weak PIN is refused before the daily cap counts it.
      change_pin(worker_a, link_a, "123456")
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("code")).to eq("pin_too_simple")

      # An 8-digit PIN is allowed.
      change_pin(worker_a, link_a, "58203917")
      expect(response).to have_http_status(:ok), response.body

      # A coworker's PIN gets a neutral error that never says it is taken (no enumeration).
      change_pin(worker_a, link_a, other_pin)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to eq("code" => "pin_unavailable", "error" => "That PIN can't be used. Pick a different one.")

      # Choosing another unused 6-digit PIN succeeds and updates the lookup digest.
      before_digest = credential_for(employee_a).pin_lookup_digest
      chosen_pin = %w[482917 593826 739184].find { |candidate| candidate != other_pin }
      change_pin(worker_a, link_a, chosen_pin)
      expect(response).to have_http_status(:ok), response.body
      expect(credential_for(employee_a).pin_lookup_digest).not_to eq(before_digest)
      expect(Timekeeping::KioskPinVerifier.verify_pin(chosen_pin, credential_for(employee_a).pin_verifier)).to be(true)

      # Option A: "Get a new PIN" generates a strong 6-digit PIN shown once with no-store.
      post "/api/v1/employee/kiosk_pin/generate", headers: worker_headers(worker_a, link_a)
      expect(response).to have_http_status(:ok), response.body
      expect(response.headers["Cache-Control"]).to include("no-store")
      generated = response.parsed_body.fetch("pin")
      expect(generated).to match(/\A\d{6}\z/)
      expect(Timekeeping::KioskPinVerifier.verify_pin(generated, credential_for(employee_a).pin_verifier)).to be(true)

      # Rejected attempts count toward the 5-per-24h cap (2 chosen + 1 rejected + 1 generated = 4 so far).
      change_pin(worker_a, link_a, other_pin)
      expect(response).to have_http_status(:unprocessable_entity)

      # 6th attempt in 24h is rate-limited.
      change_pin(worker_a, link_a, "849273")
      expect(response).to have_http_status(:too_many_requests)
      expect(response.parsed_body.fetch("code")).to eq("pin_change_limited")
    end
  end

  it "keeps PIN values out of request logs" do
    filter = ActiveSupport::ParameterFilter.new(Rails.application.config.filter_parameters)
    expect(filter.filter("pin" => "5821", "pin_confirmation" => "5821")).to eq(
      "pin" => "[FILTERED]", "pin_confirmation" => "[FILTERED]"
    )
  end
end
