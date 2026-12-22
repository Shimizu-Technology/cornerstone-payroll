# frozen_string_literal: true

require "rails_helper"

# AIRE kiosk PIN carry-over (Timekeeping::KioskLegacyPins). Every PIN, digest
# and key here is made up in the test; no real AIRE value is used.
RSpec.describe "Kiosk AIRE PIN carry-over", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:company) do
    create(:company,
      organization: organization,
      name: "Carry Over Demo Co",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "carry-over-kiosk-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "carry-over-kiosk-demo" })
  end
  let(:admin) { create(:user, role: :super_admin, organization: organization, company: company, clerk_id: "user_carry_over_admin") }
  let(:employee_a) { create(:employee, company: company, department: nil, first_name: "Test", last_name: "Alpha") }
  let(:employee_b) { create(:employee, company: company, department: nil, first_name: "Test", last_name: "Bravo") }
  let(:auth) { ->(_locked) { admin } }
  let(:legacy_key) { SecureRandom.hex(64) }

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    saved_key = ENV[Timekeeping::KioskLegacyPins::ENV_NAME]
    ENV[DemoOutbound::ENV_KEY] = "carry.over.kiosk@demo-clock.example"
    example.run
  ensure
    ENV[DemoOutbound::ENV_KEY] = saved
    saved_key.nil? ? ENV.delete(Timekeeping::KioskLegacyPins::ENV_NAME) : ENV[Timekeeping::KioskLegacyPins::ENV_NAME] = saved_key
  end

  before do
    ENV[Timekeeping::KioskLegacyPins::ENV_NAME] = legacy_key
    # A demo company can't hold an AIRE source, so its mapping can't exist
    # here; the mapping specs are in spec/tasks/kiosk_legacy_pins_rake_spec.rb.
    allow(Timekeeping::KioskLegacyPins).to receive(:mapping_current?).and_return(true)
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
      @site = assignments.create_site!(company: company, params: { name: "Carry Site", code: "CAR" }, authorize: auth)[:id]
      [ employee_a, employee_b ].each do |employee|
        assignments.assign_worker!(company: company, employee_id: employee.id,
          params: { site_ids: [ @site ], primary_site_id: @site }, authorize: auth)
      end
    end
  end

  def admin_headers
    bearer(admin.clerk_id).merge("X-Company-Id" => company.id.to_s, "CONTENT_TYPE" => "application/json")
  end

  def pair_kiosk!(name, site_id = @site, headers: admin_headers)
    post "/api/v1/admin/timekeeping_kiosks", params: { site_id: site_id, name: name }.to_json, headers: headers
    expect(response).to have_http_status(:created), response.body
    device_id = response.parsed_body.dig("device", "id")
    post "/api/v1/kiosk/pair", params: { pairing_code: response.parsed_body.fetch("pairing_code") }.to_json,
      headers: { "CONTENT_TYPE" => "application/json" }
    expect(response).to have_http_status(:created)
    { id: device_id, token: response.parsed_body.fetch("device_token"), pair: response.parsed_body }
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

  # A made-up AIRE row: bcrypt at the lowest cost and the HMAC AIRE would
  # have stored under the test key.
  def legacy_pin!(employee, pin, expires_at: 30.days.from_now, target: company, user_id: employee.id.to_s)
    TenantScope.with_company(target.id) do
      TimekeepingKioskLegacyPin.create!(
        company_id: target.id, employee: employee, source: "aire_services", source_user_id: user_id,
        pin_digest: BCrypt::Password.create(pin, cost: BCrypt::Engine::MIN_COST),
        lookup_hash: OpenSSL::HMAC.hexdigest("SHA256", legacy_key, pin),
        expires_at: expires_at, imported_by_user: admin
      )
    end
  end

  def legacy_rows
    TenantScope.with_company(company.id) { TimekeepingKioskLegacyPin.where(company_id: company.id).to_a }
  end

  def credential_for(employee)
    TenantScope.with_company(company.id) { TimekeepingKioskWorkerCredential.find_by(company_id: company.id, employee_id: employee.id) }
  end

  def audit_rows(action)
    TenantScope.with_company(company.id) { AuditLog.where(company_id: company.id, action: action).order(:id).to_a }
  end

  # A credential still waiting for the worker to choose their own PIN.
  def pending_credential!(employee, status: "active")
    TenantScope.with_company(company.id) do
      subject = TimekeepingClockSubject.find_by!(company_id: company.id, employee_id: employee.id)
      TimekeepingKioskWorkerCredential.create!(company: company, clock_subject: subject, employee: employee,
        worker_code: "7#{employee.id}", pin_verifier: Timekeeping::KioskPinVerifier.unusable_pending_verifier,
        pin_self_set_pending: status == "active", status: status, configured_by_user: admin, configured_at: Time.current,
        disabled_at: status == "disabled" ? Time.current : nil, disabled_by_user: status == "disabled" ? admin : nil)
    end
  end

  def terminate!(employee)
    TenantScope.with_company(company.id) { employee.update_columns(status: "terminated", termination_date: Date.current - 1) }
  end

  def workspace_body
    get "/api/v1/admin/timekeeping_kiosks", headers: admin_headers
    expect(response).to have_http_status(:ok)
    response.parsed_body
  end

  def legacy_summary = workspace_body.fetch("legacy_pins")

  def seed_failures!(device, count)
    TenantScope.with_company(company.id) do
      count.times do
        TimekeepingKioskLockEvent.create!(company_id: company.id, kiosk_device_id: device[:id], kind: "failure", scope: "device",
          occurred_at: Time.current)
      end
    end
  end

  def kiosk_alerts
    TenantScope.with_company(company.id) do
      PortalNotificationEvent.where(company_id: company.id, event_type: "timekeeping_kiosk_paused").to_a
    end
  end

  def assign_custom_pin(employee, pin)
    post "/api/v1/admin/timekeeping_kiosks/workers/#{employee.id}/pin", params: { mode: "custom", pin: pin }.to_json,
      headers: admin_headers
    response
  end

  describe "sign-in with an AIRE PIN" do
    it "signs in with a 4-digit AIRE PIN, moves it to a Payroll credential, and the next sign-in uses that credential" do
      legacy_pin!(employee_a, "4826")
      device = pair_kiosk!("Front")
      expect(status_identification(device)).to eq("mode" => "pin_only", "pin_length" => 6, "pin_min" => 4, "pin_max" => 8)

      expect(sign_in(device, "4826")).to have_http_status(:created)
      expect(response.parsed_body.dig("worker", "display_name")).to eq("Test A.")
      expect(legacy_rows).to be_empty

      credential = credential_for(employee_a)
      expect(credential).to have_attributes(status: "active", legacy_pin_carried_over: true, pin_lookup_key_version: 1,
        configured_by_user_id: admin.id)
      expect(credential.pin_lookup_digest).to eq(TenantScope.with_company(company.id) { Timekeeping::KioskPinLookup.compute("4826", company_id: company.id) })
      expect(Timekeeping::KioskPinVerifier.verify_pin("4826", credential.pin_verifier)).to be(true)
      moved = audit_rows("timekeeping_kiosk#legacy_pin_moved")
      expect(moved.size).to eq(1)
      expect(moved.first.metadata.to_json).not_to include(credential.pin_verifier, credential.pin_lookup_digest)

      # The carried-over PIN keeps the keypad open to 4 to 8 digits; bcrypt is never used again.
      expect(status_identification(device)).to include("pin_min" => 4, "pin_max" => 8)
      expect(BCrypt::Password).not_to receive(:new)
      expect(sign_in(device, "4826")).to have_http_status(:created)
      expect(audit_rows("timekeeping_kiosk#legacy_pin_moved").size).to eq(1)
    end

    it "accepts an 8-digit AIRE PIN" do
      legacy_pin!(employee_b, "73915048")
      device = pair_kiosk!("Front")
      expect(sign_in(device, "73915048")).to have_http_status(:created)
      expect(credential_for(employee_b)).to have_attributes(legacy_pin_carried_over: true)
    end

    it "fills in a worker whose credential was waiting for them to set a PIN" do
      pending_id = pending_credential!(employee_a).id
      expect(credential_for(employee_a).pin_self_set_pending).to be(true)
      legacy_pin!(employee_a, "5172")
      device = pair_kiosk!("Front")

      expect(sign_in(device, "5172")).to have_http_status(:created)
      expect(credential_for(employee_a)).to have_attributes(id: pending_id, pin_self_set_pending: false, legacy_pin_carried_over: true)
    end

    it "refuses a wrong PIN like any miss, keeps the AIRE row, and counts toward the short wait" do
      legacy_pin!(employee_a, "4826")
      device = pair_kiosk!("Front")
      %w[4827 1111 48261 482600].each_with_index do |wrong, index|
        sign_in(device, wrong)
        expected = index < 3 ? "invalid_credentials" : "pin_retry_delay"
        expect(response.parsed_body.fetch("code")).to eq(expected), "attempt #{index + 1}"
      end
      expect(legacy_rows.size).to eq(1)
      expect(TenantScope.with_company(company.id) { TimekeepingKioskLockEvent.failures.where(company_id: company.id).count }).to eq(4)

      # The wait applies to the AIRE PIN too, until it ends.
      sign_in(device, "4826")
      expect(response.parsed_body.fetch("code")).to eq("pin_retry_delay")
      travel 6.seconds
      expect(sign_in(device, "4826")).to have_http_status(:created)
    end

    it "ignores an expired AIRE row and keeps the keypad at 6 digits" do
      legacy_pin!(employee_a, "4826", expires_at: 1.minute.ago)
      device = pair_kiosk!("Front")
      expect(status_identification(device)).to eq("mode" => "pin_only", "pin_length" => 6)
      expect(sign_in(device, "4826")).to have_http_status(:unauthorized)
      expect(credential_for(employee_a)).to be_nil
    end

    it "does nothing with AIRE rows when the key is not set" do
      legacy_pin!(employee_a, "4826")
      legacy_pin!(employee_b, "482691")
      ENV.delete(Timekeeping::KioskLegacyPins::ENV_NAME)
      device = pair_kiosk!("Front")

      expect(status_identification(device)).to eq("mode" => "pin_only", "pin_length" => 6)
      expect(BCrypt::Password).not_to receive(:new)
      expect(sign_in(device, "4826")).to have_http_status(:unauthorized)
      expect(sign_in(device, "482691")).to have_http_status(:unauthorized)
      expect(legacy_rows.size).to eq(2)
      # An admin may give a Payroll PIN that matches the inert row; it can never sign in.
      expect(assign_custom_pin(employee_a, "482691")).to have_http_status(:ok)
    end

    it "treats a key that is too short as missing" do
      legacy_pin!(employee_a, "4826")
      ENV[Timekeeping::KioskLegacyPins::ENV_NAME] = "short"
      device = pair_kiosk!("Front")
      expect(sign_in(device, "4826")).to have_http_status(:unauthorized)
    end

    it "never signs in with another company's AIRE row" do
      other_company = create(:company, organization: organization, name: "Other Carry Co", payroll_environment: "live", demo: true,
        subdomain_slug: "other-carry-demo",
        test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "other-carry-demo" })
      outsider = create(:employee, company: other_company, department: nil, first_name: "Test", last_name: "Other")
      legacy_pin!(outsider, "4826", target: other_company)
      device = pair_kiosk!("Front")

      expect(status_identification(device)).to eq("mode" => "pin_only", "pin_length" => 6)
      expect(sign_in(device, "4826")).to have_http_status(:unauthorized)
      # Even with a row of this company's own making the keypad wider, the other company's PIN never matches.
      legacy_pin!(employee_b, "9081")
      expect(sign_in(device, "4826")).to have_http_status(:unauthorized)
      expect(TenantScope.with_company(other_company.id) { TimekeepingKioskLegacyPin.where(company_id: other_company.id).count }).to eq(1)
      expect(credential_for(employee_b)).to be_nil
    end

    it "puts the keypad back to a fixed 6 after a 6-digit AIRE PIN moves, and counts it to rotate" do
      legacy_pin!(employee_a, "482691")
      device = pair_kiosk!("Front")
      expect(sign_in(device, "482691")).to have_http_status(:created)
      expect(credential_for(employee_a)).to have_attributes(legacy_pin_carried_over: true, pin_digits: 6)
      expect(status_identification(device)).to eq("mode" => "pin_only", "pin_length" => 6)
      expect(workspace_body).to include("pin_rotation_count" => 1)
      expect(workspace_body.fetch("legacy_pins")).to include("stored_count" => 0)
    end

    it "keeps the keypad open for a short moved PIN only while its worker can sign in" do
      legacy_pin!(employee_a, "4826")
      device = pair_kiosk!("Front")
      expect(sign_in(device, "4826")).to have_http_status(:created)
      expect(credential_for(employee_a).pin_digits).to eq(4)
      expect(workspace_body).to include("pin_rotation_count" => 1)
      expect(status_identification(device)).to include("pin_min" => 4, "pin_max" => 8)

      terminate!(employee_a)
      expect(workspace_body).to include("pin_rotation_count" => 0)
      expect(status_identification(device)).to eq("mode" => "pin_only", "pin_length" => 6)
    end

    it "uses tighter budgets while 4 to 8 digits are open, and emails on a device pause" do
      legacy_pin!(employee_a, "4826")
      device = pair_kiosk!("Front")
      seed_failures!(device, Timekeeping::KioskLockout::STRICT_DEVICE_HOURLY_FAILURES - 1)

      sign_in(device, "1111")
      expect(response).to have_http_status(:too_many_requests)
      expect(response.parsed_body.fetch("code")).to eq("kiosk_paused")
      pause = TenantScope.with_company(company.id) { TimekeepingKioskLockEvent.where(company_id: company.id, kind: "device_pause").sole }
      expect(pause).to have_attributes(trigger: "hourly_device", requires_manager: false)
      expect(kiosk_alerts.size).to eq(1)
    end

    it "keeps the normal budgets once no AIRE PIN is in play" do
      device = pair_kiosk!("Front")
      seed_failures!(device, Timekeeping::KioskLockout::STRICT_DEVICE_HOURLY_FAILURES - 1)
      expect(sign_in(device, "111111")).to have_http_status(:unauthorized)
      expect(kiosk_alerts).to be_empty
    end

    it "treats a key with surrounding whitespace as missing" do
      legacy_pin!(employee_a, "4826")
      ENV[Timekeeping::KioskLegacyPins::ENV_NAME] = "#{legacy_key}\n"
      device = pair_kiosk!("Front")
      expect(status_identification(device)).to eq("mode" => "pin_only", "pin_length" => 6)
      expect(sign_in(device, "4826")).to have_http_status(:unauthorized)
    end

    it "moves a weak AIRE PIN as it is, since the worker didn't choose it here, and counts it to rotate" do
      legacy_pin!(employee_a, "1111")
      device = pair_kiosk!("Front")
      expect(sign_in(device, "1111")).to have_http_status(:created)
      expect(credential_for(employee_a)).to have_attributes(legacy_pin_carried_over: true, pin_digits: 4)
      expect(workspace_body).to include("pin_rotation_count" => 1)
    end

    it "leaves rows no worker can use out of seats, the keypad and the lockout budgets" do
      legacy_pin!(employee_a, "4826")
      legacy_pin!(employee_b, "5937")
      terminate!(employee_a)
      pending_credential!(employee_b, status: "disabled")
      device = pair_kiosk!("Front")

      expect(status_identification(device)).to eq("mode" => "pin_only", "pin_length" => 6)
      state = TenantScope.with_company(company.id) { Timekeeping::KioskPinLength.state(company.id, minimum: 6) }
      expect(state).to have_attributes(fixed: true, strict: false, shortest: 6)
      expect(TenantScope.with_company(company.id) { Timekeeping::KioskLegacyPins.waiting_employee_ids(company.id) }).to be_empty
      expect(legacy_summary).to include("stored_count" => 2, "waiting_count" => 0)
      # Normal budgets: the strict hourly count is not a pause.
      seed_failures!(device, Timekeeping::KioskLockout::STRICT_DEVICE_HOURLY_FAILURES - 1)
      expect(sign_in(device, "111111")).to have_http_status(:unauthorized)
      expect(kiosk_alerts).to be_empty
    end

    it "keeps a disabled worker disabled" do
      pending_credential!(employee_a, status: "disabled")
      legacy_pin!(employee_a, "4826")
      device = pair_kiosk!("Front")
      expect(sign_in(device, "4826")).to have_http_status(:unauthorized)
      expect(credential_for(employee_a).status).to eq("disabled")
    end
  end

  describe "collisions" do
    it "refuses a new Payroll PIN that an unmoved AIRE worker still uses" do
      legacy_pin!(employee_a, "482691")
      expect(assign_custom_pin(employee_b, "482691")).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("code")).to eq("pin_in_use")
      # Once it has moved, it is a Payroll PIN and still taken.
      device = pair_kiosk!("Front")
      expect(sign_in(device, "482691")).to have_http_status(:created)
      expect(assign_custom_pin(employee_b, "482691").parsed_body.fetch("code")).to eq("pin_in_use")
    end

    it "never generates a PIN an unmoved AIRE worker still uses" do
      legacy_pin!(employee_a, "482691")
      draws = [ 482_691, 593_027 ]
      random = Object.new
      random.define_singleton_method(:random_number) { |_max| draws.shift }
      pin = TenantScope.with_company(company.id) { Timekeeping::KioskPinLookup.generate!(company_id: company.id, random: random) }
      expect(pin).to eq("593027")
    end

    it "refuses a PIN that is both a Payroll worker's and an AIRE worker's for both, every time, until staff give the AIRE worker a PIN" do
      expect(assign_custom_pin(employee_a, "482691")).to have_http_status(:ok)
      # Imported after the Payroll PIN was given, so the import could not see the match.
      legacy_pin!(employee_b, "482691")
      device = pair_kiosk!("Front")

      # Nobody can tell whether A or B typed it, so neither gets a session, on
      # any try, and the AIRE row stays so a retry can't reach A's session.
      3.times do |attempt|
        travel 6.seconds
        expect(sign_in(device, "482691")).to have_http_status(:forbidden), "attempt #{attempt + 1}"
        expect(response.parsed_body).to eq("code" => "shared_pin_needs_manager",
          "error" => "This PIN can't be used right now. Please see your manager.")
      end
      expect(TenantScope.with_company(company.id) { TimekeepingKioskSession.where(company_id: company.id).count }).to eq(0)
      expect(legacy_rows.map(&:employee_id)).to eq([ employee_b.id ])
      expect(credential_for(employee_b)).to be_nil
      # Each refusal is a strike, so the shared PIN can't be tried without limit.
      expect(TenantScope.with_company(company.id) { TimekeepingKioskLockEvent.failures.where(company_id: company.id).count }).to eq(3)

      # Staff hear once: one audit row and one email, naming no worker in the email.
      conflicts = audit_rows("timekeeping_kiosk#legacy_pin_conflict")
      expect(conflicts.map { |row| row.metadata.slice("legacy_employee_id", "legacy_pin_id") })
        .to eq([ { "legacy_employee_id" => employee_b.id, "legacy_pin_id" => legacy_rows.first.id } ])
      alerts = TenantScope.with_company(company.id) do
        PortalNotificationEvent.where(company_id: company.id, event_type: "timekeeping_kiosk_pin_conflict").to_a
      end
      expect(alerts.size).to eq(1)
      expect(alerts.first.metadata.to_json).not_to include("482691", "Bravo", "Alpha")
      expect(legacy_summary.fetch("conflict_employee_ids")).to eq([ employee_b.id ])

      expect(legacy_summary.fetch("replace_pin_employee_ids")).to eq([ employee_a.id ])

      # Staff give the AIRE worker a Payroll PIN: their row goes. They still know
      # A's PIN, so it stays refused until A has a new one too.
      expect(assign_custom_pin(employee_b, "593027")).to have_http_status(:ok)
      expect(legacy_rows).to be_empty
      expect(legacy_summary.fetch("conflict_employee_ids")).to eq([])
      travel 6.seconds
      expect(sign_in(device, "593027")).to have_http_status(:created)
      expect(response.parsed_body.dig("worker", "display_name")).to eq("Test B.")
      # B's sign-in reset the short wait the three refusals started.
      expect(sign_in(device, "482691")).to have_http_status(:forbidden)
      expect(response.parsed_body.fetch("code")).to eq("shared_pin_needs_manager")

      expect(assign_custom_pin(employee_a, "715364")).to have_http_status(:ok)
      expect(legacy_summary.fetch("replace_pin_employee_ids")).to eq([])
      travel 6.seconds
      expect(sign_in(device, "715364")).to have_http_status(:created)
      expect(response.parsed_body.dig("worker", "display_name")).to eq("Test A.")
      expect(sign_in(device, "482691")).to have_http_status(:unauthorized)
    end

    it "shows the conflict only while that AIRE row is usable: a re-import or a disabled credential settles it" do
      expect(assign_custom_pin(employee_a, "482691")).to have_http_status(:ok)
      legacy_pin!(employee_b, "482691")
      device = pair_kiosk!("Front")
      expect(sign_in(device, "482691")).to have_http_status(:forbidden)
      expect(legacy_summary.fetch("conflict_employee_ids")).to eq([ employee_b.id ])

      # A re-import replaces the rows; the old conflict was about the old row.
      TenantScope.with_company(company.id) { TimekeepingKioskLegacyPin.where(company_id: company.id).delete_all }
      legacy_pin!(employee_b, "593027")
      expect(legacy_summary.fetch("conflict_employee_ids")).to eq([])

      # A disabled credential settles it too.
      TenantScope.with_company(company.id) { TimekeepingKioskLegacyPin.where(company_id: company.id).delete_all }
      legacy_pin!(employee_b, "482691")
      travel 6.seconds
      expect(sign_in(device, "482691")).to have_http_status(:forbidden)
      expect(legacy_summary.fetch("conflict_employee_ids")).to eq([ employee_b.id ])
      pending_credential!(employee_b, status: "disabled")
      expect(legacy_summary.fetch("conflict_employee_ids")).to eq([])
      # With B's row unusable the row is retired, but B knows A's PIN, so it
      # stays refused until A has a new one.
      travel 6.seconds
      expect(sign_in(device, "482691")).to have_http_status(:forbidden)
      expect(legacy_rows).to be_empty
      expect(legacy_summary.fetch("replace_pin_employee_ids")).to eq([ employee_a.id ])
    end

    it "lets Give PINs settle a shared PIN: both workers get a new PIN, then each signs in with their own" do
      expect(assign_custom_pin(employee_a, "482691")).to have_http_status(:ok)
      legacy_pin!(employee_b, "482691")
      device = pair_kiosk!("Front")
      expect(sign_in(device, "482691")).to have_http_status(:forbidden)
      expect(legacy_summary.fetch("conflict_employee_ids")).to eq([ employee_b.id ])

      post "/api/v1/admin/timekeeping_kiosks/workers/pins/assign_all", params: {}.to_json, headers: admin_headers
      expect(response).to have_http_status(:ok), response.body
      slips = response.parsed_body.fetch("pins").index_by { |slip| slip["employee_id"].to_i }
      expect(slips.keys).to contain_exactly(employee_a.id, employee_b.id)
      expect(legacy_rows).to be_empty
      expect(legacy_summary.fetch("conflict_employee_ids")).to eq([])
      expect(legacy_summary.fetch("replace_pin_employee_ids")).to eq([])

      travel 6.seconds
      expect(sign_in(device, "482691")).to have_http_status(:unauthorized)
      expect(sign_in(device, slips.fetch(employee_a.id).fetch("pin"))).to have_http_status(:created)
      expect(response.parsed_body.dig("worker", "display_name")).to eq("Test A.")
      expect(sign_in(device, slips.fetch(employee_b.id).fetch("pin"))).to have_http_status(:created)
      expect(response.parsed_body.dig("worker", "display_name")).to eq("Test B.")
    end

    it "treats a shared PIN typed at a site neither worker is assigned to as an ordinary miss" do
      expect(assign_custom_pin(employee_a, "482691")).to have_http_status(:ok)
      legacy_pin!(employee_b, "482691")
      other_site = TenantScope.with_company(company.id) do
        Timekeeping::Assignments.new.create_site!(company: company, params: { name: "Far Site", code: "FAR" }, authorize: auth)[:id]
      end
      device = pair_kiosk!("Far tablet", other_site)

      expect(Timekeeping::KioskPinVerifier).to receive(:dummy_verify!).once.and_call_original
      expect(Timekeeping::KioskPinVerifier).not_to receive(:verify_pin)
      expect(sign_in(device, "482691")).to have_http_status(:unauthorized)
      expect(response.parsed_body).to eq("code" => "invalid_credentials", "error" => "Invalid worker code or PIN.")
      # No conflict was recorded or emailed, and the row stays for the AIRE worker.
      expect(audit_rows("timekeeping_kiosk#legacy_pin_conflict")).to be_empty
      expect(TenantScope.with_company(company.id) do
        PortalNotificationEvent.where(company_id: company.id, event_type: "timekeeping_kiosk_pin_conflict").count
      end).to eq(0)
      expect(legacy_rows.map(&:employee_id)).to eq([ employee_b.id ])
    end

    it "retires the row when the AIRE worker couldn't sign in anyway, and still refuses the Payroll PIN they know until it is replaced" do
      expect(assign_custom_pin(employee_a, "482691")).to have_http_status(:ok)
      legacy_pin!(employee_b, "482691")
      terminate!(employee_b)
      device = pair_kiosk!("Front")

      expect(sign_in(device, "482691")).to have_http_status(:forbidden)
      expect(response.parsed_body.fetch("code")).to eq("shared_pin_needs_manager")
      expect(TenantScope.with_company(company.id) { TimekeepingKioskSession.where(company_id: company.id).count }).to eq(0)
      expect(legacy_rows).to be_empty
      expect(TenantScope.with_company(company.id) { TimekeepingKioskLockEvent.failures.where(company_id: company.id).count }).to eq(1)
      expect(audit_rows("timekeeping_kiosk#legacy_pin_retired").map { |row| row.metadata["legacy_employee_id"] }).to eq([ employee_b.id ])
      expect(audit_rows("timekeeping_kiosk#legacy_pin_conflict").map { |row| row.metadata["credential_id"] })
        .to eq([ credential_for(employee_a).id ])
      alerts = TenantScope.with_company(company.id) do
        PortalNotificationEvent.where(company_id: company.id, event_type: "timekeeping_kiosk_pin_conflict").to_a
      end
      expect(alerts.size).to eq(1)
      expect(legacy_summary.fetch("conflict_employee_ids")).to eq([])
      expect(legacy_summary.fetch("replace_pin_employee_ids")).to eq([ employee_a.id ])

      # A tablet at a site A isn't assigned to treats it as an ordinary miss.
      other_site = TenantScope.with_company(company.id) do
        Timekeeping::Assignments.new.create_site!(company: company, params: { name: "Far Site", code: "FAR" }, authorize: auth)[:id]
      end
      far = pair_kiosk!("Far tablet", other_site)
      travel 6.seconds
      expect(sign_in(far, "482691")).to have_http_status(:unauthorized)

      expect(assign_custom_pin(employee_a, "715364")).to have_http_status(:ok)
      travel 6.seconds
      expect(sign_in(device, "715364")).to have_http_status(:created)
      expect(legacy_summary.fetch("replace_pin_employee_ids")).to eq([])
    end

    it "changes nothing when that PIN is typed at a site where neither worker is assigned, or the Payroll worker can't sign in" do
      expect(assign_custom_pin(employee_a, "482691")).to have_http_status(:ok)
      legacy_pin!(employee_b, "482691")
      terminate!(employee_b)
      other_site = TenantScope.with_company(company.id) do
        Timekeeping::Assignments.new.create_site!(company: company, params: { name: "Far Site", code: "FAR" }, authorize: auth)[:id]
      end
      far = pair_kiosk!("Far tablet", other_site)

      expect(Timekeeping::KioskPinVerifier).not_to receive(:verify_pin)
      expect(sign_in(far, "482691")).to have_http_status(:unauthorized)
      expect(response.parsed_body).to eq("code" => "invalid_credentials", "error" => "Invalid worker code or PIN.")
      expect(legacy_rows.map(&:employee_id)).to eq([ employee_b.id ])
      expect(audit_rows("timekeeping_kiosk#legacy_pin_retired")).to be_empty
      expect(audit_rows("timekeeping_kiosk#legacy_pin_conflict")).to be_empty
      expect(TenantScope.with_company(company.id) do
        PortalNotificationEvent.where(company_id: company.id, event_type: "timekeeping_kiosk_pin_conflict").count
      end).to eq(0)
      expect(legacy_summary.fetch("replace_pin_employee_ids")).to eq([])

      # A Payroll worker who can't sign in gets the ordinary miss too, flagged or not.
      device = pair_kiosk!("Front")
      terminate!(employee_a)
      travel 6.seconds
      expect(sign_in(device, "482691")).to have_http_status(:unauthorized)
      expect(audit_rows("timekeeping_kiosk#legacy_pin_conflict")).to be_empty
      expect(legacy_rows.map(&:employee_id)).to eq([ employee_b.id ])
    end

    it "keeps a waiting AIRE worker out of Give PINs in worker number + PIN too, so their row survives" do
      legacy_pin!(employee_b, "482691")
      put "/api/v1/admin/timekeeping_kiosks/settings", params: { identification_mode: "worker_code_and_pin" }.to_json, headers: admin_headers
      expect(response).to have_http_status(:ok), response.body

      post "/api/v1/admin/timekeeping_kiosks/workers/pins/assign_all", params: {}.to_json, headers: admin_headers
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("pins").map { |slip| slip["employee_id"].to_i }).not_to include(employee_b.id)
      expect(legacy_rows.map(&:employee_id)).to eq([ employee_b.id ])
      expect(credential_for(employee_b)).to be_nil

      # And while the key is unset: the row is inert, but kept for when it is set.
      ENV.delete(Timekeeping::KioskLegacyPins::ENV_NAME)
      post "/api/v1/admin/timekeeping_kiosks/workers/pins/assign_all", params: {}.to_json, headers: admin_headers
      expect(response).to have_http_status(:ok), response.body
      expect(legacy_rows.map(&:employee_id)).to eq([ employee_b.id ])
    end

    it "refuses the Payroll PIN when the AIRE worker's credential is disabled, since they still know it" do
      expect(assign_custom_pin(employee_a, "482691")).to have_http_status(:ok)
      pending_credential!(employee_b, status: "disabled")
      legacy_pin!(employee_b, "482691")
      device = pair_kiosk!("Front")

      expect(sign_in(device, "482691")).to have_http_status(:forbidden)
      expect(legacy_rows).to be_empty
      expect(credential_for(employee_b).status).to eq("disabled")
      expect(legacy_summary.fetch("replace_pin_employee_ids")).to eq([ employee_a.id ])
    end

    it "re-checks the mapping at first sign-in: a changed mapping fails like a wrong PIN, mints nothing, and is audited" do
      legacy_pin!(employee_b, "482691")
      # As if a correction raced the sign-in, past the mapping's own callback.
      allow(Timekeeping::KioskLegacyPins).to receive(:mapping_current?).and_return(false)
      device = pair_kiosk!("Front")

      expect(Timekeeping::KioskPinVerifier).to receive(:dummy_verify!).once.and_call_original
      expect(sign_in(device, "482691")).to have_http_status(:unauthorized)
      expect(response.parsed_body).to eq("code" => "invalid_credentials", "error" => "Invalid worker code or PIN.")
      expect(credential_for(employee_a)).to be_nil
      expect(credential_for(employee_b)).to be_nil
      expect(legacy_rows).to be_empty
      expect(audit_rows(Timekeeping::KioskLegacyPins::MAPPING_CHANGED_ACTION).map { |row| row.metadata.slice("legacy_employee_id", "trigger") })
        .to eq([ { "legacy_employee_id" => employee_b.id, "trigger" => "sign_in" } ])
    end
  end

  describe "admin view" do
    it "counts AIRE PINs not yet moved, leaves those workers out of Give PINs, and expires them" do
      legacy_pin!(employee_a, "4826")
      get "/api/v1/admin/timekeeping_kiosks", headers: admin_headers
      expect(response).to have_http_status(:ok)
      body = response.parsed_body
      expect(body.fetch("legacy_pins")).to include("key_configured" => true, "waiting_count" => 1, "stored_count" => 1)
      expect(body.to_json).not_to include(legacy_rows.first.pin_digest, legacy_rows.first.lookup_hash)
      rows = body.fetch("workers").index_by { |row| row.fetch("employee_id") }
      expect(rows.dig(employee_a.id.to_s, "legacy_pin_waiting")).to be(true)
      expect(rows.dig(employee_b.id.to_s, "legacy_pin_waiting")).to be(false)
      expect(body.dig("bulk_pins", "create_count")).to eq(1)

      post "/api/v1/admin/timekeeping_kiosks/workers/pins/assign_all", params: {}.to_json, headers: admin_headers
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("pins").map { |slip| slip.fetch("employee_id") }).to eq([ employee_b.id.to_s ])
      expect(legacy_rows.size).to eq(1)

      post "/api/v1/admin/timekeeping_kiosks/legacy_pins/expire", params: {}.to_json, headers: admin_headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("deleted_count" => 1)
      expect(response.parsed_body.fetch("legacy_pins")).to include("waiting_count" => 0, "stored_count" => 0)
      expect(legacy_rows).to be_empty
      expect(audit_rows("timekeeping_kiosk#legacy_pins_expired").map { |row| row.metadata["deleted_count"] }).to eq([ 1 ])
    end

    it "deletes a worker's AIRE row when staff give them a Payroll PIN" do
      legacy_pin!(employee_a, "4826")
      expect(assign_custom_pin(employee_a, "593027")).to have_http_status(:ok)
      expect(legacy_rows).to be_empty
      expect(credential_for(employee_a).legacy_pin_carried_over).to be(false)
    end

    it "gives client managers no way to expire AIRE PINs" do
      TenantScope.with_company(company.id) do
        unless ModuleSwitch.on?(company, Timekeeping::PhoneClock::SWITCH_KEY)
          ModuleSwitch.turn_on_for_demo!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: admin, expected_id: nil)
        end
      end
      manager = create(:user, organization: organization, company: company, role: :client, client_access_level: "manager",
        email: ENV.fetch(DemoOutbound::ENV_KEY), clerk_id: "user_carry_over_client_manager")
      CompanyAssignment.create!(user: manager, company: company)
      headers = bearer(manager.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true)
        .merge("X-Company-Id" => company.id.to_s, "CONTENT_TYPE" => "application/json")
      legacy_pin!(employee_a, "4826")

      # The manager does reach the client kiosk page, so the refusal below is about the action.
      get "/api/v1/client/timekeeping_kiosks", headers: headers
      expect(response).to have_http_status(:ok), response.body
      post "/api/v1/client/timekeeping_kiosks/legacy_pins/expire", params: {}.to_json, headers: headers
      expect(response.status).to be_in([ 403, 404 ])
      expect(legacy_rows.size).to eq(1)

      expect do
        TenantScope.with_company(company.id) do
          Timekeeping::Kiosk.new(audience: :client).expire_legacy_pins!(company: company, authorize: ->(_locked) { manager })
        end
      end.to raise_error(Timekeeping::Kiosk::ForbiddenError)
      expect(legacy_rows.size).to eq(1)
    end

    it "lets only staff who can manage kiosks expire AIRE PINs" do
      viewer = create(:user, role: :accountant, organization: organization, company: company, clerk_id: "user_carry_over_viewer")
      legacy_pin!(employee_a, "4826")
      post "/api/v1/admin/timekeeping_kiosks/legacy_pins/expire", params: {}.to_json,
        headers: bearer(viewer.clerk_id).merge("X-Company-Id" => company.id.to_s, "CONTENT_TYPE" => "application/json")
      expect(response.status).to be_in([ 403, 404 ])
      expect(legacy_rows.size).to eq(1)
    end
  end
end
