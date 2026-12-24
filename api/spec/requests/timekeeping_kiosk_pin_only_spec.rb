# frozen_string_literal: true

require "rails_helper"

# p1.08 B2 PIN only and kiosk settings (spec 6.1, 6.2, 8.2, 8.3, 8.8, 11.3 B2).
RSpec.describe "Kiosk PIN only and settings", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:company) do
    create(:company,
      organization: organization,
      name: "PIN Only Demo Co",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "pin-only-kiosk-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "pin-only-kiosk-demo" })
  end
  let(:admin) { create(:user, role: :super_admin, organization: organization, company: company, clerk_id: "user_pin_only_admin") }
  let(:viewer_user) { create(:user, role: :accountant, organization: organization, company: company, clerk_id: "user_pin_only_viewer") }
  let(:employee_a) { create(:employee, company: company, department: nil, first_name: "Ana", last_name: "Cruz") }
  let(:employee_b) { create(:employee, company: company, department: nil, first_name: "Ben", last_name: "Santos") }
  let(:employee_other_site) { create(:employee, company: company, department: nil, first_name: "Lina", last_name: "Reyes") }
  let(:auth) { ->(_locked) { admin } }

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = "pin.only.kiosk@demo-clock.example"
    example.run
  ensure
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
      assignments = Timekeeping::Assignments.new
      @site_a = assignments.create_site!(company: company, params: { name: "Tamuning Clinic", code: "TAM" }, authorize: auth)[:id]
      @site_b = assignments.create_site!(company: company, params: { name: "Hagatna Annex", code: "HAG" }, authorize: auth)[:id]
      [ employee_a, employee_b ].each do |employee|
        assignments.assign_worker!(company: company, employee_id: employee.id,
          params: { site_ids: [ @site_a ], primary_site_id: @site_a }, authorize: auth)
      end
      assignments.assign_worker!(company: company, employee_id: employee_other_site.id,
        params: { site_ids: [ @site_b ], primary_site_id: @site_b }, authorize: auth)
    end
  end

  def admin_headers(user = admin)
    bearer(user.clerk_id).merge("X-Company-Id" => company.id.to_s, "CONTENT_TYPE" => "application/json")
  end

  def json_headers(device)
    { "CONTENT_TYPE" => "application/json", "X-Kiosk-Device-Token" => device[:token] }
  end

  def pair_kiosk!(name, site_id = @site_a)
    post "/api/v1/admin/timekeeping_kiosks", params: { site_id: site_id, name: name }.to_json, headers: admin_headers
    expect(response).to have_http_status(:created)
    device_id = response.parsed_body.dig("device", "id")
    post "/api/v1/kiosk/pair",
      params: { pairing_code: response.parsed_body.fetch("pairing_code") }.to_json,
      headers: { "CONTENT_TYPE" => "application/json" }
    expect(response).to have_http_status(:created)
    { id: device_id, token: response.parsed_body.fetch("device_token"), pair: response.parsed_body }
  end

  def assign_pin!(employee)
    post "/api/v1/admin/timekeeping_kiosks/workers/#{employee.id}/pin", params: {}.to_json, headers: admin_headers
    expect(response).to have_http_status(:ok), response.body
    expect(response.headers["Cache-Control"]).to include("no-store")
    response.parsed_body.fetch("pin")
  end

  def sign_in_pin(device, pin)
    post "/api/v1/kiosk/sessions", params: { pin: pin }.to_json, headers: json_headers(device)
    response
  end

  def sign_in_code(device, code, pin)
    post "/api/v1/kiosk/sessions", params: { worker_code: code, pin: pin }.to_json, headers: json_headers(device)
    response
  end

  def update_settings!(body = {}, status: :ok, **fields)
    put "/api/v1/admin/timekeeping_kiosks/settings", params: body.merge(fields).to_json, headers: admin_headers
    expect(response).to have_http_status(status), response.body
    response.parsed_body
  end

  def credential_for(employee)
    TenantScope.with_company(company.id) { TimekeepingKioskWorkerCredential.find_by!(company_id: company.id, employee_id: employee.id) }
  end

  def audit_rows(action)
    TenantScope.with_company(company.id) { AuditLog.where(company_id: company.id, action: action).order(:id).to_a }
  end

  def probe_alerts
    TenantScope.with_company(company.id) do
      PortalNotificationEvent.where(company_id: company.id, event_type: "timekeeping_kiosk_pin_probe").order(:id).to_a
    end
  end

  def next_worker_number
    highest = TenantScope.with_company(company.id) do
      TimekeepingKioskWorkerCredential.where(company_id: company.id)
        .where("worker_code ~ '^[0-9]{1,18}$'").maximum(Arel.sql("worker_code::bigint")).to_i
    end
    ([ highest, 1000 ].max + 1).to_s
  end

  def unused_pin(*taken)
    (900_001..999_999).lazy.map(&:to_s).find { |pin| !taken.include?(pin) }
  end

  # Fills the company with active PIN-only credentials straight in the
  # database (one shared verifier, so no scrypt per row).
  def seed_active_credentials!(count)
    verifier = Timekeeping::KioskPinVerifier.hash_pin("482916")
    employees = Array.new(count) { |i| create(:employee, company: company, department: nil, first_name: "Seed#{i}", last_name: "Worker") }
    TenantScope.with_company(company.id) do
      employees.each_with_index do |employee, i|
        subject = TimekeepingClockSubject.create!(company: company, employee: employee, subject_kind: "employee")
        TimekeepingKioskWorkerCredential.create!(company: company, clock_subject: subject, employee: employee,
          worker_code: "S#{format('%04d', i)}", pin_verifier: verifier, status: "active", configured_by_user: admin,
          configured_at: Time.current,
          pin_lookup_digest: Timekeeping::KioskPinLookup.compute(format("%06d", 300_000 + i), company_id: company.id),
          pin_lookup_key_version: 1)
      end
    end
    employees
  end

  describe "defaults" do
    it "reads PIN only for a new company and worker number + PIN once it has more than 100 active credentials" do
      settings = TenantScope.with_company(company.id) { Timekeeping::KioskSettings.for(company) }
      expect(settings).to have_attributes(identification_mode: "pin_only", pin_length: 6, persisted: false,
        break_types: %w[unpaid_meal])
      expect(Timekeeping::KioskSettings::PIN_ONLY_LIMIT).to eq(100)

      seed_active_credentials!(101)
      expect(TenantScope.with_company(company.id) { Timekeeping::KioskSettings.for(company).identification_mode })
        .to eq("worker_code_and_pin")
    end
  end

  describe "status and pair" do
    it "return the identification, break types, renew_by and phone_clock_allowed for each mode" do
      device = pair_kiosk!("Front")
      expect(device[:pair]).to include(
        "identification" => { "mode" => "pin_only", "pin_length" => 6 },
        "break_types" => %w[unpaid_meal],
        "phone_clock_allowed" => true
      )
      expect(Time.iso8601(device[:pair].fetch("renew_by"))).to eq(Time.iso8601(device[:pair].dig("device", "expires_at")))

      update_settings!(identification_mode: "worker_code_and_pin", break_types: [ "paid_rest" ])
      get "/api/v1/kiosk/status", headers: { "X-Kiosk-Device-Token" => device[:token] }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include(
        "identification" => { "mode" => "worker_code_and_pin", "pin_min" => 4, "pin_max" => 8, "code_max" => 24,
                              "code_digits_only" => true },
        "break_types" => [ "paid_rest" ],
        "phone_clock_allowed" => true
      )
      expect(response.parsed_body.fetch("renew_by")).to match(/\+10:00\z/)

      # Without the employee app there is no phone clock-in to offer.
      allow_any_instance_of(CompanyFeatures).to receive(:employee_portal_enabled?).and_return(false)
      get "/api/v1/kiosk/status", headers: { "X-Kiosk-Device-Token" => device[:token] }
      expect(response.parsed_body.fetch("phone_clock_allowed")).to be(false)
    end
  end

  describe "PIN-only sign-in" do
    it "signs in with {pin} alone and adds break_types to the worker" do
      pin = assign_pin!(employee_a)
      expect(pin).to match(/\A\d{6}\z/)
      device = pair_kiosk!("Front")

      sign_in_pin(device, pin)
      expect(response).to have_http_status(:created)
      expect(response.parsed_body.dig("worker", "display_name")).to eq("Ana C.")
      expect(response.parsed_body.dig("worker", "break_types")).to eq(%w[unpaid_meal])
      expect(request.filtered_parameters["pin"]).to eq("[FILTERED]")
    end

    it "fails a real PIN at an unassigned site, a 5 or 7 digit PIN and an unknown PIN the same way, with one scrypt each" do
      pin_a = assign_pin!(employee_a)
      pin_other = assign_pin!(employee_other_site)
      # A fourth miss in a row on one tablet starts the short wait, so the
      # last case uses a second tablet.
      front = pair_kiosk!("Front")
      back = pair_kiosk!("Back")
      derivations = 0
      allow(OpenSSL::KDF).to receive(:scrypt).and_wrap_original do |original, *args, **options|
        derivations += 1
        original.call(*args, **options)
      end

      [
        [ "unassigned site", front, pin_other ],
        [ "five digits", front, pin_a[0, 5] ],
        [ "seven digits", front, "#{pin_a}1" ],
        [ "unknown PIN", back, unused_pin(pin_a, pin_other) ]
      ].each do |label, device, pin|
        derivations = 0
        sign_in_pin(device, pin)
        expect(response).to have_http_status(:unauthorized), label
        expect(response.parsed_body).to eq("code" => "invalid_credentials", "error" => "Invalid worker code or PIN."), label
        expect(derivations).to eq(1), label
      end
      expect(TenantScope.with_company(company.id) { TimekeepingKioskLockEvent.failures.pluck(:code_digest) }).to eq([ nil ] * 4)
    end

    it "answers identification_mode_changed for a body that doesn't fit the mode, with the new identification" do
      pin = assign_pin!(employee_a)
      device = pair_kiosk!("Front")

      [ { worker_code: "1101", pin: pin }, { worker_code: nil, pin: pin } ].each do |body|
        post "/api/v1/kiosk/sessions", params: body.to_json, headers: json_headers(device)
        expect(response).to have_http_status(:unprocessable_entity), body.inspect
        expect(response.parsed_body).to include("code" => "identification_mode_changed",
          "identification" => { "mode" => "pin_only", "pin_length" => 6 })
      end

      update_settings!(identification_mode: "worker_code_and_pin")
      sign_in_pin(device, pin)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include("code" => "identification_mode_changed",
        "identification" => include("mode" => "worker_code_and_pin"))
      # A mismatch is not a guess.
      expect(TenantScope.with_company(company.id) { TimekeepingKioskLockEvent.count }).to eq(0)
    end

    it "fails the old PIN when a reset lands between the lookup and the worker locks" do
      old_pin = assign_pin!(employee_a)
      device = pair_kiosk!("Front")
      credential = credential_for(employee_a)
      new_pin = unused_pin(old_pin)

      # The lookup sees the old digest; a reset commits before the locks.
      allow(Timekeeping::KioskPinLookup).to receive(:with_digests).and_wrap_original do |original, *args, **options|
        stale = original.call(*args, **options).pick(:id, :employee_id, :clock_subject_id)
        TimekeepingKioskWorkerCredential.where(id: credential.id).update_all(
          pin_verifier: Timekeeping::KioskPinVerifier.hash_pin(new_pin),
          pin_lookup_digest: Timekeeping::KioskPinLookup.compute(new_pin, company_id: company.id)
        )
        instance_double(ActiveRecord::Relation, pick: stale)
      end
      sign_in_pin(device, old_pin)
      expect(response).to have_http_status(:unauthorized)
      expect(response.parsed_body.fetch("code")).to eq("invalid_credentials")

      RSpec::Mocks.space.proxy_for(Timekeeping::KioskPinLookup).reset
      sign_in_pin(device, new_pin)
      expect(response).to have_http_status(:created)
    end

    it "signs in a V1 and a V2 credential side by side during a key rotation" do
      pin_a = assign_pin!(employee_a)
      pin_b = nil
      stub_const("Timekeeping::KioskLookupKey::CURRENT_VERSION", 2)
      pin_b = assign_pin!(employee_b)
      expect(credential_for(employee_a).pin_lookup_key_version).to eq(1)
      expect(credential_for(employee_b).pin_lookup_key_version).to eq(2)
      expect(Timekeeping::KioskLookupKey.required_versions).to eq([ 1, 2 ])

      device = pair_kiosk!("Front")
      sign_in_pin(device, pin_a)
      expect(response).to have_http_status(:created)
      sign_in_pin(device, pin_b)
      expect(response).to have_http_status(:created)
      expect(response.parsed_body.dig("worker", "display_name")).to eq("Ben S.")
    end

    it "keeps system PINs working with the worker number after a switch to worker number + PIN" do
      pin = assign_pin!(employee_a)
      device = pair_kiosk!("Front")
      code = credential_for(employee_a).worker_code
      expect(code).to match(/\A\d{4}\z/)

      update_settings!(identification_mode: "worker_code_and_pin")
      sign_in_code(device, code, pin)
      expect(response).to have_http_status(:created)
    end
  end

  describe "PUT settings" do
    it "refuses a switch to PIN only while a credential lacks a digest, until Give PINs fixes it" do
      update_settings!(identification_mode: "worker_code_and_pin")
      kiosk = Timekeeping::Kiosk.new
      TenantScope.with_company(company.id) do
        kiosk.configure_worker_credential!(company: company, employee_id: employee_a.id, worker_code: "1101", pin: "2468", authorize: auth)
        kiosk.configure_worker_credential!(company: company, employee_id: employee_b.id, worker_code: "1102", pin: "2468", authorize: auth)
      end
      expect(credential_for(employee_a).pin_lookup_digest).to be_nil

      body = update_settings!({ identification_mode: "pin_only" }, status: :conflict)
      expect(body).to include("code" => "pin_only_blocked", "missing_digest_count" => 2, "duplicate_digest_count" => 0)

      post "/api/v1/admin/timekeeping_kiosks/workers/pins/assign_all", params: {}.to_json, headers: admin_headers
      expect(response).to have_http_status(:ok)
      # The two credentials without a digest, plus the third worker who had no credential yet.
      expect(response.parsed_body.fetch("assigned_count")).to eq(3)

      expect(update_settings!(identification_mode: "pin_only")).to include(
        "settings" => include("identification_mode" => "pin_only", "configured" => true),
        "pin_only_limit" => 100, "active_credential_count" => 3
      )
      expect(audit_rows("timekeeping_kiosk#settings_updated").last.metadata).to include(
        "identification_mode_from" => "worker_code_and_pin", "identification_mode_to" => "pin_only"
      )
    end

    it "does not let a credential on a worker who is no longer eligible block the switch, but still counts duplicates across all credentials" do
      update_settings!(identification_mode: "worker_code_and_pin")
      kiosk = Timekeeping::Kiosk.new
      TenantScope.with_company(company.id) do
        kiosk.configure_worker_credential!(company: company, employee_id: employee_a.id, worker_code: "1101", pin: "2468", authorize: auth)
        kiosk.configure_worker_credential!(company: company, employee_id: employee_b.id, worker_code: "1102", pin: "2468", authorize: auth)
      end
      employee_b.update_columns(status: "terminated")

      # Only the eligible worker is missing a digest; Give PINs can fix exactly that.
      body = update_settings!({ identification_mode: "pin_only" }, status: :conflict)
      expect(body).to include("code" => "pin_only_blocked", "missing_digest_count" => 1, "duplicate_digest_count" => 0)
      post "/api/v1/admin/timekeeping_kiosks/workers/pins/assign_all", params: {}.to_json, headers: admin_headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("pins").map { |slip| slip.fetch("employee_id") })
        .to contain_exactly(employee_a.id.to_s, employee_other_site.id.to_s)
      expect(update_settings!(identification_mode: "pin_only")).to include("settings" => include("identification_mode" => "pin_only"))
    end

    it "refuses a switch to PIN only with duplicate digests" do
      update_settings!(identification_mode: "worker_code_and_pin")
      post "/api/v1/admin/timekeeping_kiosks/workers/pins/assign_all", params: {}.to_json, headers: admin_headers
      seed_active_credentials!(2)
      # Duplicates can't exist under the unique index; drop it to prove the count.
      ActiveRecord::Base.connection.execute("DROP INDEX idx_tk_kiosk_creds_pin_lookup")
      TenantScope.with_company(company.id) do
        first, second = TimekeepingKioskWorkerCredential.where(company_id: company.id).order(:id).last(2)
        second.update_columns(pin_lookup_digest: first.pin_lookup_digest)
      end

      body = update_settings!({ identification_mode: "pin_only" }, status: :conflict)
      expect(body).to include("code" => "pin_only_blocked", "missing_digest_count" => 0, "duplicate_digest_count" => 2)
    end

    it "refuses a switch to PIN only with more than 100 active credentials" do
      update_settings!(identification_mode: "worker_code_and_pin")
      seed_active_credentials!(101)
      body = update_settings!({ identification_mode: "pin_only" }, status: :conflict)
      expect(body).to include("code" => "pin_only_too_many_workers", "active_count" => 101, "limit" => 100)
    end

    it "validates the mode and break types, drops nothing silently, and needs kiosk rights" do
      update_settings!({ identification_mode: "badge" }, status: :unprocessable_entity)
      expect(response.parsed_body.fetch("code")).to eq("invalid_identification_mode")
      [ [ "nap" ], %w[paid_rest paid_rest ], "paid_rest", [ 1 ] ].each do |types|
        update_settings!({ break_types: types }, status: :unprocessable_entity)
        expect(response.parsed_body.fetch("code")).to eq("invalid_break_types"), types.inspect
      end

      choices = %w[paid_rest on_duty_meal]
      expect(update_settings!(break_types: choices)).to include("settings" => include("break_types" => choices))
      expect(update_settings!(break_types: [])).to include("settings" => include("break_types" => [], "identification_mode" => "pin_only"))

      put "/api/v1/admin/timekeeping_kiosks/settings", params: { identification_mode: "worker_code_and_pin" }.to_json,
        headers: admin_headers(viewer_user)
      expect(response).to have_http_status(:forbidden)
    end
  end

  describe "POST workers/:employee_id/pin" do
    # The whole example, setup included, runs at 2026-12-08 09:00 UTC.
    it "assigns once, resets with a new PIN, ends sessions, moves configured_at and audits the credential id only",
      frozen_at: Time.utc(2026, 12, 8, 9) do
      pin = assign_pin!(employee_a)
      credential = credential_for(employee_a)
      expect(credential).to have_attributes(status: "active", pin_lookup_key_version: 1)
      expect(response.parsed_body.fetch("credential")).to include("pin_assigned" => true, "code_typable" => true)
      first_configured_at = credential.configured_at

      device = pair_kiosk!("Front")
      sign_in_pin(device, pin)
      session_token = response.parsed_body.fetch("session_token")

      travel 1.minute
      new_pin = assign_pin!(employee_a)
      expect(new_pin).not_to eq(pin)
      expect(credential_for(employee_a).configured_at).to be > first_configured_at

      TenantScope.with_company(company.id) do
        session = TimekeepingKioskSession.find_by!(company_id: company.id, employee_id: employee_a.id)
        expect(session).to have_attributes(status: "revoked", ended_reason: "pin_reset")
      end
      post "/api/v1/kiosk/sessions/end", headers: json_headers(device).merge("X-Kiosk-Session-Token" => session_token)
      expect(response).to have_http_status(:unauthorized)

      sign_in_pin(device, pin)
      expect(response).to have_http_status(:unauthorized)
      sign_in_pin(device, new_pin)
      expect(response).to have_http_status(:created)

      rows = audit_rows("timekeeping_kiosk#worker_pin_assigned")
      expect(rows.map { |row| row.metadata.slice("credential_id", "activated", "closed_sessions_count") }).to eq([
        { "credential_id" => credential.id, "activated" => true, "closed_sessions_count" => 0 },
        { "credential_id" => credential.id, "activated" => false, "closed_sessions_count" => 1 }
      ])
      expect(rows.map(&:metadata).to_json).not_to include(pin, new_pin)
    end

    it "refuses the 101st credential but always resets an active worker at 100" do
      seed_active_credentials!(99)
      assign_pin!(employee_a)

      post "/api/v1/admin/timekeeping_kiosks/workers/#{employee_b.id}/pin", params: {}.to_json, headers: admin_headers
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include("code" => "pin_only_size_limit", "active_count" => 100, "limit" => 100)

      assign_pin!(employee_a)

      # Re-enabling a disabled credential activates it, so it counts too.
      TenantScope.with_company(company.id) do
        Timekeeping::Kiosk.new.disable_worker_credential!(company: company, employee_id: employee_a.id, authorize: auth)
      end
      assign_pin!(employee_b)
      post "/api/v1/admin/timekeeping_kiosks/workers/#{employee_a.id}/pin", params: {}.to_json, headers: admin_headers
      expect(response.parsed_body.fetch("code")).to eq("pin_only_size_limit")
    end

    it "is for PIN-only companies only, and the module must be on" do
      update_settings!(identification_mode: "worker_code_and_pin")
      post "/api/v1/admin/timekeeping_kiosks/workers/#{employee_a.id}/pin", params: {}.to_json, headers: admin_headers
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("code")).to eq("pin_only_required")

      TenantScope.with_company(company.id) do
        open_switch = CompanyModuleSwitch.open.find_by!(company: company, key: Timekeeping::Kiosk::SWITCH_KEY)
        ModuleSwitch.turn_off!(company, Timekeeping::Kiosk::SWITCH_KEY, actor: admin, expected_id: open_switch.id, reason: "Pause")
      end
      post "/api/v1/admin/timekeeping_kiosks/workers/#{employee_a.id}/pin", params: {}.to_json, headers: admin_headers
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body.fetch("code")).to eq("module_switched_off")
    end
  end

  describe "POST workers/:employee_id/pin/check" do
    let(:in_use) { { "available" => false, "code" => "pin_in_use", "error" => "That PIN is already in use at this company. Pick a different one." } }

    def check_pin(employee, pin, user: admin)
      post "/api/v1/admin/timekeeping_kiosks/workers/#{employee.id}/pin/check", params: { pin: pin }.to_json,
        headers: admin_headers(user)
      response
    end

    def minute_key(scope, user = admin)
      Timekeeping::KioskTypedPinLimiter.new(user: user, company: company, endpoint: "spec", strict: false)
        .counter_key("typed", scope, "minute")
    end

    # Seeds this minute's counters so this request is the Nth: user: 31 means
    # 30 were already counted.
    def stub_buckets(user: 1, company: 1)
      # Held inside one minute, so the seeded window is the request's.
      unless @minute_held
        travel_to(Time.current.beginning_of_minute + 5.seconds)
        @minute_held = true
      end
      cache = Timekeeping::KioskTypedPinLimiter.cache
      { "user" => user, "company" => company }.each do |scope, count|
        cache.write(minute_key(scope), count - 1, raw: true)
      end
    end

    it "says why a typed PIN can't be used, refuses weak PINs, and changes nothing" do
      taken = assign_pin!(employee_a)
      own = assign_pin!(employee_b)
      audit_count = AuditLog.count

      # Generated PINs are random 6-digit PINs, so pick one neither drew.
      free_pin = %w[582039 582047 582053].find { |candidate| ![ taken, own ].include?(candidate) }
      expect(check_pin(employee_a, free_pin)).to have_http_status(:ok)
      expect(response.parsed_body).to eq("available" => true)
      %w[123456 654321 111111 121212 123123].each do |weak|
        check_pin(employee_a, weak)
        expect(response.parsed_body).to include("available" => false, "code" => "pin_too_simple"), weak
      end
      # The company minimum is 6, so a 4-digit PIN is a bad request; 8 digits are fine.
      expect(check_pin(employee_a, "5820")).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include("code" => "invalid_pin", "error" => "PIN must be 6 to 8 digits.")
      expect(check_pin(employee_a, "58203917")).to have_http_status(:ok)
      expect(response.parsed_body).to eq("available" => true)
      expect(response.headers["Cache-Control"]).to include("no-store")
      expect(request.filtered_parameters["pin"]).to eq("[FILTERED]")

      check_pin(employee_b, taken)
      expect(response.parsed_body).to eq(in_use)
      # The worker's own PIN reads the same, so checking one PIN against each
      # worker can't tell staff whose it is.
      check_pin(employee_b, own)
      expect(response.parsed_body).to eq(in_use)

      TenantScope.with_company(company.id) { credential_for(employee_b).update!(worker_code: "619384") }
      check_pin(employee_b, "619384")
      expect(response.parsed_body).to include("available" => false, "code" => "pin_matches_worker_number")
      # A worker without a credential is checked against the number they would get next.
      check_pin(employee_other_site, "619385")
      expect(response.parsed_body).to eq("available" => false, "code" => "pin_matches_worker_number",
        "error" => "That PIN matches this worker's time clock number. Pick a different one.")
      check_pin(employee_other_site, "619386")
      expect(response.parsed_body).to eq("available" => true)

      expect(AuditLog.count).to eq(audit_count)
      expect(credential_for(employee_b).worker_code).to eq("619384")
    end

    it "refuses saving a typed PIN that is the worker's own current PIN, like any PIN in use" do
      own = assign_pin!(employee_a)
      post "/api/v1/admin/timekeeping_kiosks/workers/#{employee_a.id}/pin", params: { mode: "custom", pin: own }.to_json,
        headers: admin_headers
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to eq(in_use.except("available"))
    end

    it "needs the company's minimum length, PIN only, kiosk rights and a worker in this company" do
      expect(check_pin(employee_a, "12345")).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("code")).to eq("invalid_pin")

      expect(check_pin(employee_a, "123456", user: viewer_user)).to have_http_status(:forbidden)

      other_company = create(:company, organization: organization)
      outsider = create(:employee, company: other_company, department: nil)
      expect(check_pin(outsider, "123456")).to have_http_status(:not_found)
      expect(response.parsed_body.fetch("code")).to eq("employee_not_found")

      update_settings!(identification_mode: "worker_code_and_pin")
      expect(check_pin(employee_a, "123456")).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("code")).to eq("pin_only_required")
    end

    it "limits checks and typed-PIN saves together, per administrator and per company" do
      stub_buckets(user: 30, company: 60)
      expect(check_pin(employee_a, "123456")).to have_http_status(:ok)

      stub_buckets(user: 31)
      expect(check_pin(employee_a, "123456")).to have_http_status(:too_many_requests)
      expect(response.headers["Retry-After"]).to eq("60")
      expect(response.parsed_body.fetch("code")).to eq("pin_check_rate_limited")

      # A typed-PIN save draws from the same bucket, so it can't probe past the limit.
      post "/api/v1/admin/timekeeping_kiosks/workers/#{employee_a.id}/pin", params: { mode: "custom", pin: "123456" }.to_json,
        headers: admin_headers
      expect(response).to have_http_status(:too_many_requests)
      expect(TenantScope.with_company(company.id) { TimekeepingKioskWorkerCredential.where(employee_id: employee_a.id).exists? })
        .to be(false)

      # The company ceiling holds across administrators.
      stub_buckets(user: 2, company: 61)
      expect(check_pin(employee_a, "123456")).to have_http_status(:too_many_requests)
    end

    it "doesn't count an administrator's throttled requests against the company" do
      stub_buckets(user: 31)
      expect(check_pin(employee_a, "123456")).to have_http_status(:too_many_requests)
      expect(Timekeeping::KioskTypedPinLimiter.cache.read(minute_key("company"), raw: true).to_i).to eq(0)
      expect(Timekeeping::KioskTypedPinLimiter.cache.read(minute_key("user"), raw: true).to_i).to eq(30)
    end

    it "never limits generated PINs or letting a worker set their own" do
      stub_buckets(user: 99, company: 99)
      expect(assign_pin!(employee_a)).to match(/\A\d{6}\z/)
    end

    it "records one security audit row for the first refusal in a minute, without the PIN" do
      stub_buckets(user: 31)
      check_pin(employee_a, "482917")
      stub_buckets(user: 32)
      check_pin(employee_a, "482917")
      stub_buckets(user: 5, company: 61)
      post "/api/v1/admin/timekeeping_kiosks/workers/#{employee_b.id}/pin", params: { mode: "custom", pin: "482917" }.to_json,
        headers: admin_headers
      expect(response).to have_http_status(:too_many_requests)

      rows = audit_rows(Api::V1::Admin::TimekeepingKiosksController::TYPED_PIN_LIMITED_ACTION)
      expect(rows.map { |row| [ row.event_category, row.user_id, row.record_type, row.record_id ] })
        .to eq([ [ "security", admin.id, "Company", company.id ] ] * 2)
      expect(rows.map(&:metadata)).to eq([
        { "limit_scope" => "user", "limit_window" => "minute", "limit" => 30, "limit_per_minute" => 30, "strict" => false, "kind" => "typed",
          "endpoint" => "check_worker_pin", "employee_id" => employee_a.id.to_s },
        { "limit_scope" => "company", "limit_window" => "minute", "limit" => 60, "limit_per_minute" => 60, "strict" => false, "kind" => "typed",
          "endpoint" => "assign_worker_pin", "employee_id" => employee_b.id.to_s }
      ])
      expect(rows.map(&:metadata).to_json).not_to include("482917")
      # A per-minute refusal is audited but not emailed.
      expect(probe_alerts).to be_empty
    end

    describe "hourly and daily budgets" do
      let(:limiter) { Timekeeping::KioskTypedPinLimiter }

      # Ten minutes into an hour, so minute and hour windows don't turn over mid-test.
      before { travel_to(Time.current.beginning_of_hour + 10.minutes + 5.seconds) }
      after { travel_back }

      def budgets(user: {}, company: {})
        base = limiter::NORMAL
        {
          "user" => base["user"].merge("minute" => 1_000, "hour" => 1_000, "day" => 1_000).merge(user),
          "company" => base["company"].merge("minute" => 1_000, "hour" => 1_000, "day" => 1_000).merge(company)
        }
      end

      it "stops a user after the rolling hour's budget, audits it and emails the kiosk admins once" do
        stub_const("#{limiter}::NORMAL", budgets(user: { "hour" => 3 }))
        3.times { expect(check_pin(employee_a, "582039")).to have_http_status(:ok) }

        expect(check_pin(employee_a, "582039")).to have_http_status(:too_many_requests)
        expect(response.parsed_body).to eq("code" => "pin_check_rate_limited",
          "error" => "Too many PIN checks this hour. Try again later, or use Give PINs.")
        expect(response.headers["Retry-After"]).to eq("900")
        # A custom save spends from the same budget.
        post "/api/v1/admin/timekeeping_kiosks/workers/#{employee_a.id}/pin", params: { mode: "custom", pin: "582039" }.to_json,
          headers: admin_headers
        expect(response).to have_http_status(:too_many_requests)

        rows = audit_rows(limiter::LIMITED_ACTION)
        expect(rows.map { |row| row.metadata.slice("limit_scope", "limit_window", "limit", "strict") })
          .to eq([ { "limit_scope" => "user", "limit_window" => "hour", "limit" => 3, "strict" => false } ])
        expect(rows.first).to have_attributes(event_category: "security", user_id: admin.id)
        expect(probe_alerts.map { |event| event.metadata["kind"] }).to eq([ "hour" ])
        expect(probe_alerts.first.metadata.to_json).not_to include("582039")

        # Refused retries aren't counted, so they don't stretch the lockout.
        2.times { expect(check_pin(employee_a, "582039")).to have_http_status(:too_many_requests) }

        # 55 minutes on is 5 past the next hour: the last hour's 3 checks still
        # weigh 3 x 55/60, rounded down to 2, so one more fits and then the rolling
        # hour is full again. (A fixed hour would allow 3; counted retries, none.)
        travel 55.minutes
        expect(check_pin(employee_a, "582039")).to have_http_status(:ok)
        expect(check_pin(employee_a, "582039")).to have_http_status(:too_many_requests)
        travel 2.hours
        expect(check_pin(employee_a, "582039")).to have_http_status(:ok)
      end

      it "doesn't spend a user's budget on a request the company's budget refuses" do
        stub_const("#{limiter}::NORMAL", budgets(user: { "hour" => 2 }, company: { "hour" => 1 }))
        other_admin = create(:user, role: :super_admin, organization: organization, company: company, clerk_id: "user_pin_only_admin_two")
        expect(check_pin(employee_a, "582039", user: other_admin)).to have_http_status(:ok)
        3.times { expect(check_pin(employee_a, "582039")).to have_http_status(:too_many_requests) }

        stub_const("#{limiter}::NORMAL", budgets(user: { "hour" => 2 }))
        2.times { expect(check_pin(employee_a, "582039")).to have_http_status(:ok) }
        expect(check_pin(employee_a, "582039")).to have_http_status(:too_many_requests)
        expect(audit_rows(limiter::LIMITED_ACTION).map { |row| row.metadata["limit_scope"] }).to eq(%w[company user])
      end

      it "refuses, closed, when the budgets can't be counted" do
        allow(limiter.cache).to receive(:increment).and_return(nil)
        expect(check_pin(employee_a, "582039")).to have_http_status(:service_unavailable)
        expect(response.parsed_body.fetch("code")).to eq("pin_check_unavailable")
        expect(response.headers["Retry-After"]).to eq("60")

        post "/api/v1/admin/timekeeping_kiosks/workers/#{employee_a.id}/pin", params: {}.to_json, headers: admin_headers
        expect(response).to have_http_status(:service_unavailable)
        expect(TenantScope.with_company(company.id) { TimekeepingKioskWorkerCredential.where(employee_id: employee_a.id).count }).to eq(0)
      end

      it "gives generated PINs their own hourly budget, audited and emailed; Give PINs and Let them set it don't spend it" do
        stub_const("#{limiter}::GENERATE_NORMAL", {
          "user" => { "hour" => 2, "day" => 1_000 }, "company" => { "hour" => 1_000, "day" => 1_000 }
        })
        assign_pin!(employee_a)
        post "/api/v1/admin/timekeeping_kiosks/workers/#{employee_a.id}/pin", params: { mode: "generate" }.to_json,
          headers: admin_headers
        expect(response).to have_http_status(:ok)
        before_pin = credential_for(employee_a).pin_lookup_digest

        post "/api/v1/admin/timekeeping_kiosks/workers/#{employee_a.id}/pin", params: {}.to_json, headers: admin_headers
        expect(response).to have_http_status(:too_many_requests)
        expect(response.parsed_body).to eq("code" => "pin_check_rate_limited",
          "error" => "Too many new PINs this hour. Try again later, or use Give PINs.")
        expect(credential_for(employee_a).pin_lookup_digest).to eq(before_pin)
        # Typed checks keep their own budget.
        expect(check_pin(employee_b, "582039")).to have_http_status(:ok)

        rows = audit_rows(limiter::LIMITED_ACTION)
        expect(rows.map { |row| row.metadata.slice("kind", "limit_scope", "limit_window", "limit", "endpoint") })
          .to eq([ { "kind" => "generate", "limit_scope" => "user", "limit_window" => "hour", "limit" => 2,
                     "endpoint" => "assign_worker_pin" } ])
        expect(probe_alerts.map { |event| event.metadata["kind"] }).to eq([ "generate_hour" ])

        post "/api/v1/admin/timekeeping_kiosks/workers/#{employee_b.id}/pin", params: { mode: "worker_self_set" }.to_json,
          headers: admin_headers
        # "Let them set it" returns no PIN, so the budget doesn't apply.
        expect(response).not_to have_http_status(:too_many_requests)
      end

      def run_give_pins(body = {})
        post "/api/v1/admin/timekeeping_kiosks/workers/pins/assign_all", params: body.to_json, headers: admin_headers
        response
      end

      it "gives Give PINs runs their own budget, audited and emailed, and a tighter one for rotating" do
        stub_const("#{limiter}::BULK_NORMAL", { "user" => { "hour" => 2, "day" => 1_000 }, "company" => { "hour" => 1_000, "day" => 1_000 } })
        stub_const("#{limiter}::BULK_ROTATE", { "user" => { "hour" => 1, "day" => 1_000 }, "company" => { "hour" => 1_000, "day" => 1_000 } })
        assign_pin!(employee_a)
        2.times { expect(run_give_pins).to have_http_status(:ok), response.body }
        expect(run_give_pins).to have_http_status(:too_many_requests)
        expect(response.parsed_body).to eq("code" => "pin_check_rate_limited",
          "error" => "Give PINs was run too many times this hour. Try again later.")
        expect(response.headers["Retry-After"]).to eq("900")

        # A rotation without its confirmation draws nothing, so it spends nothing.
        2.times { expect(run_give_pins(rotate_valid: true)).to have_http_status(:unprocessable_entity) }
        valid = response.parsed_body.fetch("valid_pin_count")
        expect(run_give_pins(rotate_valid: true, confirm: "ROTATE #{valid}")).to have_http_status(:ok), response.body
        before_pin = credential_for(employee_a).pin_lookup_digest
        expect(run_give_pins(rotate_valid: true, confirm: "ROTATE #{valid}")).to have_http_status(:too_many_requests)
        expect(credential_for(employee_a).pin_lookup_digest).to eq(before_pin)

        rows = audit_rows(limiter::LIMITED_ACTION)
        expect(rows.map { |row| row.metadata.slice("kind", "limit_window", "endpoint") })
          .to eq([ { "kind" => "bulk", "limit_window" => "hour", "endpoint" => "assign_all_worker_pins" },
                   { "kind" => "bulk_rotate", "limit_window" => "hour", "endpoint" => "assign_all_worker_pins" } ])
        expect(probe_alerts.map { |event| event.metadata["kind"] }).to eq(%w[bulk_hour bulk_rotate_hour])
      end

      it "counts the credentials Give PINs repairs as generated PINs" do
        stub_const("#{limiter}::GENERATE_NORMAL", { "user" => { "hour" => 2, "day" => 1_000 }, "company" => { "hour" => 1_000, "day" => 1_000 } })
        assign_pin!(employee_a)
        # A credential with no PIN-only PIN, as after a switch back from worker number + PIN.
        TenantScope.with_company(company.id) { credential_for(employee_a).update_columns(pin_lookup_digest: nil, pin_lookup_key_version: nil, pin_digits: nil) }
        expect(run_give_pins).to have_http_status(:ok), response.body
        expect(response.parsed_body.fetch("assigned_count") - response.parsed_body.fetch("created_count")).to eq(1)

        post "/api/v1/admin/timekeeping_kiosks/workers/#{employee_b.id}/pin", params: {}.to_json, headers: admin_headers
        expect(response).to have_http_status(:too_many_requests)
        expect(response.parsed_body.fetch("error")).to eq("Too many new PINs this hour. Try again later, or use Give PINs.")
      end

      it "refuses a Give PINs run whose repairs would pass the generated-PIN budget, before drawing any" do
        stub_const("#{limiter}::GENERATE_NORMAL", { "user" => { "hour" => 1, "day" => 1_000 }, "company" => { "hour" => 1_000, "day" => 1_000 } })
        stub_const("#{limiter}::GENERATE_STRICT", limiter::GENERATE_NORMAL)
        [ employee_a, employee_b ].each do |employee|
          TenantScope.with_company(company.id) do
            Timekeeping::Kiosk.new.assign_worker_pin!(company: company, employee_id: employee.id, authorize: auth, mode: "generate")
            credential_for(employee).update_columns(pin_lookup_digest: nil, pin_lookup_key_version: nil, pin_digits: nil)
          end
        end
        before = [ employee_a, employee_b ].map { |employee| credential_for(employee).pin_verifier }
        expect(run_give_pins).to have_http_status(:too_many_requests)
        expect(response.parsed_body.fetch("error")).to eq("Too many new PINs this hour. Try again later, or use Give PINs.")
        expect([ employee_a, employee_b ].map { |employee| credential_for(employee).pin_verifier }).to eq(before)
        expect(audit_rows(limiter::LIMITED_ACTION).map { |row| row.metadata.slice("kind", "endpoint") })
          .to eq([ { "kind" => "generate", "endpoint" => "assign_all_worker_pins" } ])
        expect(probe_alerts.map { |event| event.metadata["kind"] }).to eq([ "generate_hour" ])
        # The run itself wasn't counted either.
        stub_const("#{limiter}::GENERATE_NORMAL", { "user" => { "hour" => 1_000, "day" => 1_000 }, "company" => { "hour" => 1_000, "day" => 1_000 } })
        stub_const("#{limiter}::GENERATE_STRICT", limiter::GENERATE_NORMAL)
        stub_const("#{limiter}::BULK_NORMAL", { "user" => { "hour" => 1, "day" => 1 }, "company" => { "hour" => 1, "day" => 1 } })
        stub_const("#{limiter}::BULK_STRICT", limiter::BULK_NORMAL)
        expect(run_give_pins).to have_http_status(:ok), response.body
      end

      it "keeps the strict budgets after a switch to worker number + PIN, and budgets a manager's PIN there" do
        update_settings!(pin_length: 4)
        update_settings!(identification_mode: "worker_code_and_pin")
        expect(limiter.strict?(company)).to be(true)

        stub_const("#{limiter}::GENERATE_STRICT", { "user" => { "hour" => 1, "day" => 1_000 }, "company" => { "hour" => 1_000, "day" => 1_000 } })
        put "/api/v1/admin/timekeeping_kiosks/workers/#{employee_a.id}/credential",
          params: { worker_code: "1101", pin: "2468" }.to_json, headers: admin_headers
        expect(response).to have_http_status(:ok), response.body
        put "/api/v1/admin/timekeeping_kiosks/workers/#{employee_b.id}/credential",
          params: { worker_code: "1102", pin: "3579" }.to_json, headers: admin_headers
        expect(response).to have_http_status(:too_many_requests)
        expect(TenantScope.with_company(company.id) { TimekeepingKioskWorkerCredential.where(employee_id: employee_b.id).exists? })
          .to be(false)
      end

      it "spends nothing, minute buckets included, on a request it refuses or can't count" do
        stub_const("#{limiter}::NORMAL", budgets(user: { "hour" => 1 }))
        expect(check_pin(employee_a, "582039")).to have_http_status(:ok)
        cache = limiter.cache
        keys = cache.instance_variable_get(:@data).keys.grep(/:typed:/)
        before = keys.to_h { |key| [ key, cache.read(key) ] }
        3.times { expect(check_pin(employee_a, "582039")).to have_http_status(:too_many_requests) }
        expect(keys.to_h { |key| [ key, cache.read(key) ] }).to eq(before)

        allow(cache).to receive(:read_multi).and_raise(StandardError)
        expect(check_pin(employee_b, "582039")).to have_http_status(:service_unavailable)
        expect(keys.to_h { |key| [ key, cache.read(key) ] }).to eq(before)
      end

      it "uses the strict generate budgets once PIN-only PINs can be shorter than 6 digits" do
        stub_const("#{limiter}::GENERATE_STRICT", {
          "user" => { "hour" => 1_000, "day" => 1 }, "company" => { "hour" => 1_000, "day" => 1_000 }
        })
        update_settings!(pin_length: 4)
        assign_pin!(employee_a)
        post "/api/v1/admin/timekeeping_kiosks/workers/#{employee_b.id}/pin", params: {}.to_json, headers: admin_headers
        expect(response).to have_http_status(:too_many_requests)
        expect(response.parsed_body.fetch("error")).to eq("Too many new PINs today. Try again tomorrow, or use Give PINs.")
        expect(audit_rows(limiter::LIMITED_ACTION).last.metadata).to include("kind" => "generate", "strict" => true, "limit" => 1)
      end

      it "in strict mode, emails when a paced sweep reaches 75% of the daily budget" do
        stub_const("#{limiter}::STRICT", budgets(user: { "day" => 4 }))
        update_settings!(pin_length: 4)
        2.times { expect(check_pin(employee_a, "5820")).to have_http_status(:ok) }
        expect(audit_rows(limiter::NEAR_CAP_ACTION)).to be_empty
        2.times { expect(check_pin(employee_a, "5820")).to have_http_status(:ok) }

        rows = audit_rows(limiter::NEAR_CAP_ACTION)
        expect(rows.map { |row| row.metadata.slice("limit_scope", "limit", "strict") })
          .to eq([ { "limit_scope" => "user", "limit" => 4, "strict" => true } ])
        expect(probe_alerts.map { |event| event.metadata["kind"] }).to eq([ "near_cap" ])
      end

      it "in strict mode, emails after 5 in-use answers in a rolling day" do
        # Early in a UTC day, so the 8 hours below stay inside one day window.
        travel_to(Time.current.utc.beginning_of_day + 10.minutes + 5.seconds)
        stub_const("#{limiter}::STRICT", budgets)
        update_settings!(pin_length: 4)
        taken = assign_pin!(employee_a)
        # A random 4-digit PIN can equal the time clock number employee_b would
        # get next (worker numbers count up from 1001); that check answers first.
        taken = assign_pin!(employee_a) while taken == next_worker_number
        4.times do |i|
          check_pin(employee_b, taken)
          travel 2.hours if i < 3
        end
        expect(audit_rows(limiter::IN_USE_ACTION)).to be_empty
        travel 2.hours
        expect(check_pin(employee_b, taken).parsed_body.fetch("code")).to eq("pin_in_use")

        rows = audit_rows(limiter::IN_USE_ACTION)
        expect(rows.map { |row| row.metadata.slice("window", "in_use_count", "threshold") })
          .to eq([ { "window" => "day", "in_use_count" => 5, "threshold" => 5 } ])
        expect(probe_alerts.map { |event| event.metadata["kind"] }).to eq([ "in_use_day" ])
      end

      it "stops a user after the rolling day's budget, and the company after its hourly one" do
        stub_const("#{limiter}::NORMAL", budgets(user: { "day" => 2 }))
        2.times { expect(check_pin(employee_a, "582039")).to have_http_status(:ok) }
        expect(check_pin(employee_a, "582039")).to have_http_status(:too_many_requests)
        expect(response.parsed_body.fetch("error")).to eq("Too many PIN checks today. Try again tomorrow, or use Give PINs.")
        expect(audit_rows(limiter::LIMITED_ACTION).map { |row| row.metadata["limit_window"] }).to eq([ "day" ])
        expect(probe_alerts.map { |event| event.metadata["kind"] }).to eq([ "day" ])
      end

      it "holds the company's hourly budget across administrators" do
        other_admin = create(:user, role: :super_admin, organization: organization, company: company, clerk_id: "user_pin_only_admin_two")
        stub_const("#{limiter}::NORMAL", budgets(company: { "hour" => 2 }))
        expect(check_pin(employee_a, "582039")).to have_http_status(:ok)
        expect(check_pin(employee_a, "582039", user: other_admin)).to have_http_status(:ok)
        expect(check_pin(employee_a, "582039", user: other_admin)).to have_http_status(:too_many_requests)
        expect(check_pin(employee_a, "582039")).to have_http_status(:too_many_requests)
        expect(audit_rows(limiter::LIMITED_ACTION).map { |row| row.metadata.slice("limit_scope", "limit_window") })
          .to eq([ { "limit_scope" => "company", "limit_window" => "hour" } ])
      end

      it "uses the strict budgets once PIN-only PINs can be shorter than 6 digits" do
        stub_const("#{limiter}::NORMAL", budgets(user: { "minute" => 5 }))
        stub_const("#{limiter}::STRICT", budgets(user: { "minute" => 1 }))
        2.times { expect(check_pin(employee_a, "582039")).to have_http_status(:ok) }
        expect(limiter.strict?(company)).to be(false)

        update_settings!(pin_length: 4)
        expect(limiter.strict?(company)).to be(true)
        travel 1.minute
        expect(check_pin(employee_a, "5820")).to have_http_status(:ok)
        expect(check_pin(employee_a, "5820")).to have_http_status(:too_many_requests)
        expect(audit_rows(limiter::LIMITED_ACTION).last.metadata).to include("limit" => 1, "strict" => true)
      end

      it "audits and emails once when one user gets many in-use answers in an hour" do
        stub_const("#{limiter}::IN_USE_PER_HOUR", 3)
        taken = assign_pin!(employee_a)
        2.times { check_pin(employee_b, taken) }
        expect(audit_rows(limiter::IN_USE_ACTION)).to be_empty
        check_pin(employee_b, taken)
        post "/api/v1/admin/timekeeping_kiosks/workers/#{employee_b.id}/pin", params: { mode: "custom", pin: taken }.to_json,
          headers: admin_headers
        expect(response.parsed_body.fetch("code")).to eq("pin_in_use")

        rows = audit_rows(limiter::IN_USE_ACTION)
        expect(rows.size).to eq(1)
        expect(rows.first.metadata).to include("window" => "hour", "threshold" => 3, "endpoint" => "check_worker_pin")
        expect(rows.first.metadata.to_json).not_to include(taken)
        expect(probe_alerts.map { |event| event.metadata["kind"] }).to eq([ "in_use" ])
      end
    end
  end

  describe "PUT workers/:employee_id/credential" do
    it "refuses a manager-chosen PIN in PIN only" do
      put "/api/v1/admin/timekeeping_kiosks/workers/#{employee_a.id}/credential",
        params: { worker_code: "1101", pin: "246810" }.to_json, headers: admin_headers
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("code")).to eq("pin_assigned_by_system")
      expect(request.filtered_parameters["pin"]).to eq("[FILTERED]")
      expect(TenantScope.with_company(company.id) { TimekeepingKioskWorkerCredential.count }).to eq(0)
    end

    it "clears the lookup digest in worker number + PIN, so manager PINs may repeat" do
      pin = assign_pin!(employee_a)
      update_settings!(identification_mode: "worker_code_and_pin")
      put "/api/v1/admin/timekeeping_kiosks/workers/#{employee_a.id}/credential",
        params: { worker_code: "1101", pin: "2468" }.to_json, headers: admin_headers
      expect(response).to have_http_status(:ok)
      put "/api/v1/admin/timekeeping_kiosks/workers/#{employee_b.id}/credential",
        params: { worker_code: "1102", pin: "2468" }.to_json, headers: admin_headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("credential")).to include("pin_assigned" => false, "code_typable" => true)
      expect(credential_for(employee_a)).to have_attributes(pin_lookup_digest: nil, pin_lookup_key_version: nil)

      device = pair_kiosk!("Front")
      sign_in_code(device, "1101", pin)
      expect(response).to have_http_status(:unauthorized)
      sign_in_code(device, "1101", "2468")
      expect(response).to have_http_status(:created)
    end
  end

  describe "POST workers/pins/assign_all" do
    # employee_a has a valid system PIN; employee_b a manager-chosen one with
    # no lookup digest, set after a switch to worker number + PIN.
    before do
      @valid_pin = assign_pin!(employee_a)
      update_settings!(identification_mode: "worker_code_and_pin")
      TenantScope.with_company(company.id) do
        Timekeeping::Kiosk.new.configure_worker_credential!(company: company, employee_id: employee_b.id, worker_code: "W-1",
          pin: "1357", authorize: auth)
      end
    end

    it "fixes missing digests, gives workers without a credential a PIN, and audits counts and ids without PINs" do
      valid_digest = credential_for(employee_a).pin_lookup_digest

      post "/api/v1/admin/timekeeping_kiosks/workers/pins/assign_all", params: {}.to_json, headers: admin_headers
      expect(response).to have_http_status(:ok)
      expect(response.headers["Cache-Control"]).to include("no-store")
      slips = response.parsed_body.fetch("pins")
      expect(slips.map { |slip| slip.fetch("employee_id") }).to contain_exactly(employee_b.id.to_s, employee_other_site.id.to_s)
      expect(slips.find { |slip| slip.fetch("employee_id") == employee_b.id.to_s }).to include("full_name" => employee_b.full_name, "worker_code" => "W-1")
      expect(response.parsed_body).to include("assigned_count" => 2, "created_count" => 1, "skipped_for_limit_count" => 0)
      expect(credential_for(employee_a).pin_lookup_digest).to eq(valid_digest)
      expect(credential_for(employee_b).pin_lookup_digest).to be_present
      expect(credential_for(employee_other_site)).to have_attributes(status: "active", pin_lookup_digest: be_present)
      expect(TenantScope.with_company(company.id) { TimekeepingKioskWorkerCredential.count }).to eq(3)

      audit = audit_rows("timekeeping_kiosk#worker_pins_assigned").sole
      expect(audit.metadata).to include("rotate_valid" => false, "assigned_count" => 2, "needing_count" => 1, "valid_count" => 1,
        "created_count" => 1, "skipped_for_limit_count" => 0)
      expect(audit.metadata.fetch("credential_ids"))
        .to contain_exactly(credential_for(employee_b).id, credential_for(employee_other_site).id)
      expect(audit.metadata.to_json).not_to include(slips.first.fetch("pin"), slips.last.fetch("pin"), @valid_pin)

      # Nothing left to fix: the switch now succeeds.
      update_settings!(identification_mode: "pin_only")
    end

    it "repairs duplicate digests by default while leaving valid credentials untouched" do
      TenantScope.with_company(company.id) do
        Timekeeping::Kiosk.new.configure_worker_credential!(company: company, employee_id: employee_other_site.id,
          worker_code: "W-2", pin: "2468", authorize: auth)
      end
      post "/api/v1/admin/timekeeping_kiosks/workers/pins/assign_all", params: {}.to_json, headers: admin_headers
      expect(response).to have_http_status(:ok)

      valid_digest = credential_for(employee_a).pin_lookup_digest
      ActiveRecord::Base.connection.execute("DROP INDEX idx_tk_kiosk_creds_pin_lookup")
      duplicate_digest = credential_for(employee_b).pin_lookup_digest
      TenantScope.with_company(company.id) do
        credential_for(employee_other_site).update_columns(pin_lookup_digest: duplicate_digest)
      end

      post "/api/v1/admin/timekeeping_kiosks/workers/pins/assign_all", params: {}.to_json, headers: admin_headers
      expect(response).to have_http_status(:ok)
      slips = response.parsed_body.fetch("pins")
      expect(slips.map { |slip| slip.fetch("employee_id") })
        .to contain_exactly(employee_b.id.to_s, employee_other_site.id.to_s)

      expect(credential_for(employee_a).pin_lookup_digest).to eq(valid_digest)
      repaired_digests = [ employee_b, employee_other_site ].map { |emp| credential_for(emp).pin_lookup_digest }
      expect(repaired_digests.uniq.length).to eq(2)
      expect(repaired_digests).not_to include(valid_digest)

      audit = audit_rows("timekeeping_kiosk#worker_pins_assigned").last
      expect(audit.metadata).to include("rotate_valid" => false, "assigned_count" => 2, "needing_count" => 2, "valid_count" => 1)
      expect(audit.metadata.fetch("credential_ids"))
        .to contain_exactly(credential_for(employee_b).id, credential_for(employee_other_site).id)

      update_settings!(identification_mode: "pin_only")
    end

    it "rotates valid PINs only with the matching confirm" do
      post "/api/v1/admin/timekeeping_kiosks/workers/pins/assign_all", params: {}.to_json, headers: admin_headers
      before_digests = [ employee_a, employee_b, employee_other_site ].map { |employee| credential_for(employee).pin_lookup_digest }

      [ nil, "ROTATE 1", "rotate 3", 3 ].each do |confirm|
        post "/api/v1/admin/timekeeping_kiosks/workers/pins/assign_all", params: { rotate_valid: true, confirm: confirm }.to_json,
          headers: admin_headers
        expect(response).to have_http_status(:unprocessable_entity), confirm.inspect
        expect(response.parsed_body).to include("code" => "rotation_confirmation_mismatch", "valid_pin_count" => 3)
      end

      post "/api/v1/admin/timekeeping_kiosks/workers/pins/assign_all", params: { rotate_valid: true, confirm: "ROTATE 3" }.to_json,
        headers: admin_headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("assigned_count")).to eq(3)
      after_digests = [ employee_a, employee_b, employee_other_site ].map { |employee| credential_for(employee).pin_lookup_digest }
      expect(after_digests & before_digests).to be_empty
      expect(audit_rows("timekeeping_kiosk#worker_pins_assigned").last.metadata).to include("rotate_valid" => true, "assigned_count" => 3)
    end
  end

  describe "POST workers/pins/assign_all for workers without a credential" do
    def give_pins!(body = {})
      post "/api/v1/admin/timekeeping_kiosks/workers/pins/assign_all", params: body.to_json, headers: admin_headers
      expect(response).to have_http_status(:ok), response.body
      response.parsed_body
    end

    it "covers the same active workers the Workers list counts as needing a PIN, and never anyone else" do
      assign_pin!(employee_a)
      post "/api/v1/admin/timekeeping_kiosks/workers/#{employee_a.id}/credential/disable", params: {}.to_json, headers: admin_headers
      expect(response).to have_http_status(:ok)
      inactive = create(:employee, company: company, department: nil, first_name: "Old", last_name: "Hand", status: "inactive")
      terminated = create(:employee, company: company, department: nil, first_name: "Gone", last_name: "Away", status: "terminated")
      other_company_worker = create(:employee, company: create(:company, organization: organization), department: nil)

      body = give_pins!
      expect(body.fetch("pins").map { |slip| slip.fetch("employee_id") })
        .to contain_exactly(employee_b.id.to_s, employee_other_site.id.to_s)
      expect(body).to include("created_count" => 2, "skipped_for_limit_count" => 0)
      expect(body.fetch("pins")).to all(include("worker_code" => match(/\A\d+\z/), "pin" => match(/\A\d{6}\z/)))
      expect(credential_for(employee_a).status).to eq("disabled")
      TenantScope.with_company(company.id) do
        expect(TimekeepingKioskWorkerCredential.where(employee_id: [ inactive.id, terminated.id ])).to be_empty
      end
      TenantScope.with_company(other_company_worker.company_id) do
        expect(TimekeepingKioskWorkerCredential.where(employee_id: other_company_worker.id)).to be_empty
      end

      # The new PINs sign in at the kiosk, and a second run has nothing left to do.
      device = pair_kiosk!("Front desk")
      slip = body.fetch("pins").find { |row| row.fetch("employee_id") == employee_b.id.to_s }
      expect(sign_in_pin(device, slip.fetch("pin"))).to have_http_status(:created)
      expect(give_pins!).to include("pins" => [], "assigned_count" => 0, "created_count" => 0)
    end

    it "never gives a new PIN or slip to a worker who is no longer eligible, even with an active credential" do
      assign_pin!(employee_a)
      assign_pin!(employee_b)
      TenantScope.with_company(company.id) do
        # Ben's credential has no digest, so he would be repaired if he were eligible.
        credential_for(employee_b).update_columns(pin_lookup_digest: nil, pin_lookup_key_version: nil)
      end
      employee_a.update_columns(status: "inactive")
      employee_b.update_columns(status: "terminated")
      eligible_digest_before = [ credential_for(employee_a).pin_lookup_digest, credential_for(employee_b).pin_lookup_digest ]

      get "/api/v1/admin/timekeeping_kiosks", headers: admin_headers
      expect(response.parsed_body.fetch("bulk_pins")).to include(
        "repair_count" => 0, "create_count" => 1, "skipped_for_limit_count" => 0, "rotate_count" => 0, "rotate_slip_count" => 1
      )

      # Nobody eligible has a PIN to change, and a stale count is refused with the real one.
      post "/api/v1/admin/timekeeping_kiosks/workers/pins/assign_all", params: { rotate_valid: true, confirm: "ROTATE 2" }.to_json,
        headers: admin_headers
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include("code" => "rotation_confirmation_mismatch", "valid_pin_count" => 0)

      body = give_pins!
      expect(body.fetch("pins").map { |slip| slip.fetch("employee_id") }).to eq([ employee_other_site.id.to_s ])
      expect([ credential_for(employee_a).pin_lookup_digest, credential_for(employee_b).pin_lookup_digest ]).to eq(eligible_digest_before)

      # Rotating changes only the eligible worker's PIN.
      body = give_pins!(rotate_valid: true, confirm: "ROTATE 1")
      expect(body.fetch("pins").map { |slip| slip.fetch("employee_id") }).to eq([ employee_other_site.id.to_s ])
      expect([ credential_for(employee_a).pin_lookup_digest, credential_for(employee_b).pin_lookup_digest ]).to eq(eligible_digest_before)
    end

    it "gives nothing to a worker whose termination date has passed, even with an active credential" do
      assign_pin!(employee_a)
      employee_a.update_columns(termination_date: Date.current - 1.day)
      digest_before = credential_for(employee_a).pin_lookup_digest

      get "/api/v1/admin/timekeeping_kiosks", headers: admin_headers
      # Ben and Lina have no credential yet; Ana is out of both the PIN and the rotation counts.
      expect(response.parsed_body.fetch("bulk_pins")).to include(
        "repair_count" => 0, "create_count" => 2, "rotate_count" => 0, "rotate_slip_count" => 2
      )

      post "/api/v1/admin/timekeeping_kiosks/workers/pins/assign_all", params: { rotate_valid: true, confirm: "ROTATE 1" }.to_json,
        headers: admin_headers
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include("code" => "rotation_confirmation_mismatch", "valid_pin_count" => 0, "slip_count" => 2)

      body = give_pins!
      expect(body.fetch("pins").map { |slip| slip.fetch("employee_id") })
        .to contain_exactly(employee_b.id.to_s, employee_other_site.id.to_s)
      expect(credential_for(employee_a).pin_lookup_digest).to eq(digest_before)
    end

    it "re-issues an eligible worker whose PIN is shared with a terminated worker's active credential" do
      assign_pin!(employee_a)
      assign_pin!(employee_b)
      employee_b.update_columns(status: "terminated")
      # Duplicates can't exist under the unique index; drop it to prove the check.
      ActiveRecord::Base.connection.execute("DROP INDEX idx_tk_kiosk_creds_pin_lookup")
      shared_digest = credential_for(employee_a).pin_lookup_digest
      TenantScope.with_company(company.id) { credential_for(employee_b).update_columns(pin_lookup_digest: shared_digest) }

      get "/api/v1/admin/timekeeping_kiosks", headers: admin_headers
      expect(response.parsed_body.fetch("bulk_pins")).to include("repair_count" => 1, "rotate_count" => 0)

      body = give_pins!
      expect(body.fetch("pins").map { |slip| slip.fetch("employee_id") })
        .to contain_exactly(employee_a.id.to_s, employee_other_site.id.to_s)
      expect(credential_for(employee_a).pin_lookup_digest).to be_present
      expect(credential_for(employee_a).pin_lookup_digest).not_to eq(shared_digest)
      expect(credential_for(employee_b).pin_lookup_digest).to eq(shared_digest)
    end

    it "stops at the PIN-only limit and reports who was skipped" do
      seed_active_credentials!(Timekeeping::KioskSettings::PIN_ONLY_LIMIT - 1)

      # The Workers list is told the same thing before anyone clicks.
      get "/api/v1/admin/timekeeping_kiosks", headers: admin_headers
      expect(response.parsed_body.fetch("bulk_pins")).to include(
        "repair_count" => 0, "create_count" => 1, "skipped_for_limit_count" => 2,
        "rotate_count" => 99, "rotate_slip_count" => 100
      )

      body = give_pins!
      expect(body).to include("created_count" => 1, "skipped_for_limit_count" => 2, "assigned_count" => 1)
      expect(TenantScope.with_company(company.id) { Timekeeping::KioskSettings.active_credential_count(company.id) })
        .to eq(Timekeeping::KioskSettings::PIN_ONLY_LIMIT)
      expect(audit_rows("timekeeping_kiosk#worker_pins_assigned").last.metadata)
        .to include("created_count" => 1, "skipped_for_limit_count" => 2)
    end
  end

  describe "GET timekeeping_kiosks worker roster summary" do
    it "adds pay, employee app status and review group per worker without crossing companies" do
      employee_a.update_columns(employment_type: "hourly", pay_rate: 18.5)
      employee_b.update_columns(employment_type: "salary", salary_type: "annual", pay_rate: 52_000)
      TenantScope.with_company(company.id) do
        group = Timekeeping::Assignments.new.create_review_group!(company: company, params: { name: "Clinic leads" }, authorize: auth)[:id]
        Timekeeping::Assignments.new.assign_worker!(company: company, employee_id: employee_a.id,
          params: { site_ids: [ @site_a ], primary_site_id: @site_a, review_group_id: group }, authorize: auth)
      end
      worker_user = create(:user, role: :portal_employee, organization: organization, company: company, clerk_id: "user_roster_worker",
        email: "pin.only.kiosk@demo-clock.example")
      EmployeeAccountLink.create!(user: worker_user, company: company, employee: employee_b, status: "active")
      EmployeeAccountLink.create!(company: company, employee: employee_other_site, status: "invited")
      other_company = create(:company, organization: organization)
      stranger = create(:employee, company: other_company, department: nil, first_name: "Zed", last_name: "Elsewhere")

      get "/api/v1/admin/timekeeping_kiosks", headers: admin_headers
      expect(response).to have_http_status(:ok)
      workers = response.parsed_body.fetch("workers").index_by { |worker| worker.fetch("employee_id") }
      expect(workers).not_to have_key(stranger.id.to_s)
      expect(workers.fetch(employee_a.id.to_s)).to include(
        "employment_type" => "hourly", "pay_type" => "hourly", "pay_rate" => "18.5",
        "employee_app_status" => "not_invited", "review_group_name" => "Clinic leads"
      )
      expect(workers.fetch(employee_b.id.to_s)).to include(
        "employment_type" => "salary", "pay_type" => "annual", "pay_rate" => "52000.0", "review_group_name" => nil, "employee_app_status" => "active"
      )
      expect(workers.fetch(employee_other_site.id.to_s)).to include("employee_app_status" => "invited")

      # "Active" means they could set their own PIN today; a locked sign-in can't.
      TenantScope.with_company(company.id) do
        EmployeeAccountLink.find_by!(employee_id: employee_b.id).update_columns(activation_locked_until: 1.day.from_now)
      end
      get "/api/v1/admin/timekeeping_kiosks", headers: admin_headers
      locked = response.parsed_body.fetch("workers").find { |worker| worker.fetch("employee_id") == employee_b.id.to_s }
      expect(locked).to include("employee_app_status" => "inactive")
    end
  end

  describe "GET timekeeping_kiosks" do
    it "adds settings, the PIN-only limit, the active count and the pin_assigned and code_typable flags" do
      assign_pin!(employee_a)
      update_settings!(identification_mode: "worker_code_and_pin")
      TenantScope.with_company(company.id) do
        Timekeeping::Kiosk.new.configure_worker_credential!(company: company, employee_id: employee_b.id, worker_code: "AB-12",
          pin: "1357", authorize: auth)
      end

      get "/api/v1/admin/timekeeping_kiosks", headers: admin_headers
      expect(response).to have_http_status(:ok)
      body = response.parsed_body
      expect(body).to include("pin_only_limit" => 100, "pin_only_warning_at" => 90, "active_credential_count" => 2,
        "settings" => include("identification_mode" => "worker_code_and_pin", "pin_length" => 6))
      credentials = body.fetch("workers").to_h { |worker| [ worker.fetch("employee_id"), worker.fetch("credential") ] }
      expect(credentials.fetch(employee_a.id.to_s)).to include("pin_assigned" => true, "code_typable" => true)
      expect(credentials.fetch(employee_b.id.to_s)).to include("pin_assigned" => false, "code_typable" => false)
    end
  end
end
