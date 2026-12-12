# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe "ModuleSwitch demo activation", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization, client_limit: 5) }
  let(:live_company) { create(:company, organization: organization, name: "Live Client Co") }
  let(:admin) { create(:user, company: live_company, organization: organization, role: "admin", clerk_id: "demo_switch_admin") }
  let(:accountant) { create(:user, company: live_company, organization: organization, role: "accountant") }
  let(:demo_company) do
    create(:company,
      organization: organization,
      name: "Harbor Finch Kitchen",
      payroll_environment: "live",
      demo: true,
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "harbor-finch-kitchen" })
  end
  let(:practice_copy) do
    create(:company,
      organization: organization,
      name: "Live Client Sandbox",
      payroll_environment: "migration_rehearsal",
      test_workspace_purpose: "sandbox",
      migration_rehearsal_status: "ready",
      migration_source_company: live_company)
  end

  describe "ModuleSwitch.turn_on_for_demo!" do
    it "refuses non-demo live companies and writes no switch or audit row" do
      expect do
        ModuleSwitch.turn_on_for_demo!(live_company, "hr.checklists", actor: admin, expected_id: nil)
      end.to raise_error(ModuleSwitch::Forbidden, /only for demo companies/)

      expect(CompanyModuleSwitch.where(company: live_company)).to be_empty
      expect(AuditLog.where(company_id: live_company.id, action: "module_switch#turned_on")).to be_empty
    end

    it "rechecks the persisted company under FOR KEY SHARE and refuses a stale in-memory demo object" do
      stale_live = Company.find(live_company.id)
      stale_live.demo = true

      expect(stale_live.demo?).to be(true)
      expect do
        ModuleSwitch.turn_on_for_demo!(stale_live, "hr.checklists", actor: admin, expected_id: nil)
      end.to raise_error(ModuleSwitch::Forbidden, /only for demo companies/)

      expect(CompanyModuleSwitch.where(company: live_company)).to be_empty
      expect(AuditLog.where(company_id: live_company.id, action: "module_switch#turned_on")).to be_empty
    end

    it "refuses practice copies" do
      expect do
        ModuleSwitch.turn_on_for_demo!(practice_copy, "hr.checklists", actor: admin, expected_id: nil)
      end.to raise_error(ModuleSwitch::Forbidden, /only for demo companies/)

      expect(CompanyModuleSwitch.where(company: practice_copy)).to be_empty
    end

    it "refuses non-admin operators" do
      create(:company_assignment, user: accountant, company: demo_company)
      expect do
        ModuleSwitch.turn_on_for_demo!(demo_company, "hr.checklists", actor: accountant, expected_id: nil)
      end.to raise_error(ModuleSwitch::Forbidden, /Staff administrator access required/)
    end

    it "still enforces parent order, pto block, and readiness checks on demo companies" do
      expect do
        ModuleSwitch.turn_on_for_demo!(demo_company, "hr.w4_digital", actor: admin, expected_id: nil,
          checks: { "staff_script" => "Passed" })
      end.to raise_error(ModuleSwitch::Invalid, /Turn on Paper W-4 summary first/)

      expect do
        ModuleSwitch.turn_on_for_demo!(demo_company, "hr.pto_handoff", actor: admin, expected_id: nil)
      end.to raise_error(ModuleSwitch::Invalid, /payroll PTO/)

      ModuleSwitch.turn_on_for_demo!(demo_company, "hr.w4_summary", actor: admin, expected_id: nil)
      expect do
        ModuleSwitch.turn_on_for_demo!(demo_company, "hr.w4_digital", actor: admin, expected_id: nil, checks: {})
      end.to raise_error(ModuleSwitch::Invalid, /readiness check/)
    end

    it "activates SECOND_FACTOR_KEYS on demo companies with full audit evidence" do
      ModuleSwitch.turn_on_for_demo!(demo_company, "hr.w4_summary", actor: admin, expected_id: nil)
      activation = ModuleSwitch.turn_on_for_demo!(
        demo_company,
        "hr.w4_digital",
        actor: admin,
        expected_id: nil,
        checks: { "staff_script" => "Demo walkthrough" },
        reason: "Demo company setup"
      )

      expect(activation).to be_open
      expect(activation.turned_on_by).to eq(admin)
      expect(activation.checks).to contain_exactly(include(
        "key" => "staff_script",
        "result" => "Demo walkthrough"
      ))

      audit = AuditLog.where(company_id: demo_company.id, action: "module_switch#turned_on", record_id: activation.id).last
      expect(audit).to be_present
      expect(audit.user_id).to eq(admin.id)
      expect(audit.metadata).to include(
        "key" => "hr.w4_digital",
        "demo_setup" => true,
        "reason" => "Demo company setup",
        "operator_user_id" => admin.id,
        "second_factor_waived_for_demo" => true
      )
    end

    it "permits new-shape demo enablement for payroll.filing_corrections_and_notices and refuses live, practice copies, and legacy-shape demos" do
      key = ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY
      legacy_demo = create(:company,
        organization: organization,
        name: "Harbor Finch Legacy Market",
        payroll_environment: "migration_rehearsal",
        test_workspace_purpose: "demo",
        migration_rehearsal_status: "ready",
        demo: false,
        test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "harbor-finch-legacy" })

      expect do
        ModuleSwitch.turn_on_for_demo!(live_company, key, actor: admin, expected_id: nil)
      end.to raise_error(ModuleSwitch::Forbidden, /only for demo companies/)

      expect do
        ModuleSwitch.turn_on_for_demo!(practice_copy, key, actor: admin, expected_id: nil)
      end.to raise_error(ModuleSwitch::Forbidden, /only for demo companies/)

      expect do
        ModuleSwitch.turn_on_for_demo!(legacy_demo, key, actor: admin, expected_id: nil)
      end.to raise_error(ModuleSwitch::Forbidden, /new-shape demo company/)

      # Stale in-memory demo=true on a legacy demo is still refused under the company lock.
      stale_legacy = Company.find(legacy_demo.id)
      stale_legacy.demo = true
      stale_legacy.payroll_environment = "live"
      expect do
        ModuleSwitch.turn_on_for_demo!(stale_legacy, key, actor: admin, expected_id: nil)
      end.to raise_error(ModuleSwitch::Forbidden, /new-shape demo company/)
      expect(ModuleSwitch.on?(legacy_demo, key)).to be(false)

      # Existing switches still work on legacy-shape demos.
      expect(ModuleSwitch.turn_on_for_demo!(legacy_demo, "hr.checklists", actor: admin, expected_id: nil)).to be_open

      activation = ModuleSwitch.turn_on_for_demo!(
        demo_company,
        key,
        actor: admin.reload,
        expected_id: nil,
        reason: "Phase 1 demo testing"
      )
      expect(activation).to be_open
      expect(ModuleSwitch.on?(demo_company, key)).to be(true)
      audit = AuditLog.where(company_id: demo_company.id, action: "module_switch#turned_on", record_id: activation.id).last
      expect(audit.metadata).to include(
        "key" => key,
        "demo_setup" => true,
        "reason" => "Phase 1 demo testing",
        "second_factor_waived_for_demo" => false
      )
    end

    it "enforces W4GoLiveGates on hr.w4_assisted_signing (blocks without proxy secret, records server-computed checks with proxy secret)" do
      allow(W4FormEdition).to receive(:offered_on).and_return([ W4FormEdition.fetch(2026) ])
      ModuleSwitch.turn_on_for_demo!(demo_company, "hr.w4_summary", actor: admin, expected_id: nil)
      ModuleSwitch.turn_on_for_demo!(demo_company, "hr.w4_digital", actor: admin, expected_id: nil,
        checks: { "staff_script" => "Demo walkthrough" })

      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with(AssistedW4ProxyIp::SECRET_ENV).and_return(nil)

      expect do
        ModuleSwitch.turn_on_for_demo!(demo_company, W4AssistedSigning::SWITCH_KEY, actor: admin, expected_id: nil, checks: {})
      end.to raise_error(ModuleSwitch::NotReady) { |err| expect(err.failures.map(&:key)).to eq([ "assisted_proxy" ]) }
      expect(ModuleSwitch.on?(demo_company, W4AssistedSigning::SWITCH_KEY)).to be(false)

      allow(ENV).to receive(:[]).with(AssistedW4ProxyIp::SECRET_ENV).and_return("test-proxy-secret")
      expect do
        ModuleSwitch.turn_on_for_demo!(demo_company, W4AssistedSigning::SWITCH_KEY, actor: admin, expected_id: nil,
          checks: { "manual" => "disallowed" })
      end.to raise_error(ModuleSwitch::Invalid, /computed by the server/)

      activation = ModuleSwitch.turn_on_for_demo!(demo_company, W4AssistedSigning::SWITCH_KEY, actor: admin, expected_id: nil, checks: {})
      expect(activation).to be_open
      expect(activation.checks.pluck("key")).to eq(%w[w4_digital drt_answer counsel_assisted_text lock_in_guard assisted_proxy])
    end

    it "explains why assisted signing is unavailable after the Guam rollover without a final edition" do
      edition = W4FormEdition.fetch(2026)
      stub_const("W4FormEdition::EDITIONS", { edition.year => edition }.freeze)
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with(AssistedW4ProxyIp::SECRET_ENV).and_return("test-proxy-secret")

      travel_to Time.utc(2026, 12, 31, 13, 59) do
        ModuleSwitch.turn_on_for_demo!(demo_company, "hr.w4_summary", actor: admin, expected_id: nil)
        ModuleSwitch.turn_on_for_demo!(demo_company, "hr.w4_digital", actor: admin, expected_id: nil,
          checks: { "staff_script" => "Demo walkthrough" })
        ModuleSwitch.turn_on_for_demo!(demo_company, W4AssistedSigning::SWITCH_KEY, actor: admin, expected_id: nil)
        expect(W4GoLiveGates.for(demo_company).ready?(W4GoLiveGates::ASSISTED)).to be(true)
      end

      travel_to Time.utc(2026, 12, 31, 14) do
        expect(ModuleSwitch.on?(demo_company, W4AssistedSigning::SWITCH_KEY)).to be(true)
        failure = W4GoLiveGates.for(demo_company).first_failure(W4GoLiveGates::ASSISTED)
        expect(failure).to have_attributes(key: "counsel_assisted_text", code: "w4_ceremony_unavailable",
          detail: "No final Form W-4 edition is available for 2027. Electronic signing is unavailable until Payroll adds a final edition.")
      end
    end

    it "keeps both Harbor Finch signing gates ready when Guam rolls into the 2027 edition" do
      edition = register_2027_w4_edition!
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with(AssistedW4ProxyIp::SECRET_ENV).and_return("test-proxy-secret")

      travel_to Time.utc(2026, 12, 31, 13, 59) do
        ModuleSwitch.turn_on_for_demo!(demo_company, "hr.w4_summary", actor: admin, expected_id: nil)
        ModuleSwitch.turn_on_for_demo!(demo_company, "hr.w4_digital", actor: admin, expected_id: nil,
          checks: { "staff_script" => "Demo walkthrough" })
        ModuleSwitch.turn_on_for_demo!(demo_company, W4AssistedSigning::SWITCH_KEY, actor: admin, expected_id: nil)
        expect(PayrollBusinessClock.today).to eq(Date.new(2026, 12, 31))
        expect(W4FormEdition.offered_on.map(&:year)).to eq([ 2026 ])
        gates = W4GoLiveGates.for(demo_company, env: { "REQUIRE_MFA" => "true" })
        expect(gates.ready?(W4GoLiveGates::SELF_SERVICE)).to be(true)
        expect(gates.ready?(W4GoLiveGates::ASSISTED)).to be(true)
      end

      travel_to Time.new(2027, 1, 1, 0, 0, 0, "+10:00") do
        expect(PayrollBusinessClock.today).to eq(Date.new(2027, 1, 1))
        expect(W4FormEdition.offered_on).to eq([ edition ])
        expect(ModuleSwitch.on?(demo_company, W4AssistedSigning::SWITCH_KEY)).to be(true)
        gates = W4GoLiveGates.for(demo_company, env: { "REQUIRE_MFA" => "true" })

        [ W4GoLiveGates::SELF_SERVICE, W4GoLiveGates::ASSISTED ].each do |mode|
          expect(gates.checks_for(mode).select(&:blocking?).map(&:code)).not_to include("w4_ceremony_unavailable")
          expect(gates.ready?(mode)).to be(true)
          ceremony = gates.ceremony_for(mode, create_demo_draft: true, edition: edition)
          expect(ceremony.version).to include("-2027-draft-")
          expect(ceremony.text.split("\n\n").first).to eq(edition.jurat)
        end
      end
    end
  end

  describe "EmployeeAppSwitch::Update.turn_on_w4_requests_for_demo!" do
    it "refuses live companies, stale in-memory demo objects, and practice copies" do
      expect do
        EmployeeAppSwitch::Update.turn_on_w4_requests_for_demo!(company: live_company, actor: admin, reason: "Demo setup")
      end.to raise_error(EmployeeAppSwitch::Forbidden, /only for demo companies/)

      stale_live = Company.find(live_company.id)
      stale_live.demo = true
      expect do
        EmployeeAppSwitch::Update.turn_on_w4_requests_for_demo!(company: stale_live, actor: admin, reason: "Demo setup")
      end.to raise_error(EmployeeAppSwitch::Forbidden, /only for demo companies/)

      expect do
        EmployeeAppSwitch::Update.turn_on_w4_requests_for_demo!(company: practice_copy, actor: admin, reason: "Demo setup")
      end.to raise_error(EmployeeAppSwitch::Forbidden, /only for demo companies/)
    end
  end

  describe "ModuleSwitch.turn_on! and HTTP controller second-factor gate" do
    it "keeps second-factor enforcement intact on ModuleSwitch.turn_on! for both live and demo companies" do
      [ live_company, demo_company ].each do |target|
        ModuleSwitch.turn_on!(target, "hr.w4_summary", actor: admin, expected_id: nil)
        expect do
          ModuleSwitch.turn_on!(target, "hr.w4_digital", actor: admin, expected_id: nil,
            checks: { "staff_script" => "Walkthrough" }, session_claims: nil)
        end.to raise_error(ModuleSwitch::StepUpRequired)
      end
    end

    it "returns the MFA enrollment 403 payload via HTTP even for a demo company when second factor is not enrolled" do
      ModuleSwitch.turn_on!(demo_company, "hr.w4_summary", actor: admin, expected_id: nil)

      allow_any_instance_of(ApplicationController).to receive(:auth_disabled?).and_return(true)
      allow_any_instance_of(ApplicationController).to receive(:current_user).and_return(admin)
      allow_any_instance_of(ApplicationController).to receive(:current_user_id).and_return(admin.id)

      patch "/api/v1/admin/companies/#{demo_company.id}/module_switches",
        params: { key: "hr.w4_digital", on: true, expected_id: nil, checks: { staff_script: "Walkthrough" } },
        headers: { "X-Company-Id" => demo_company.id.to_s },
        as: :json

      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to eq(
        "code" => MfaPolicy::ENROLLMENT_REQUIRED_CODE,
        "error" => "Set up two-step sign-in on your own account before turning on Digital W-4."
      )
      expect(ModuleSwitch.on?(demo_company, "hr.w4_digital")).to be(false)
    end

    it "returns the second-factor reverification 403 payload via HTTP when second factor is stale on a demo company" do
      ModuleSwitch.turn_on!(demo_company, "hr.w4_summary", actor: admin, expected_id: nil)

      patch "/api/v1/admin/companies/#{demo_company.id}/module_switches",
        params: { key: "hr.w4_digital", on: true, expected_id: nil, checks: { staff_script: "Walkthrough" } },
        headers: bearer(admin.clerk_id, fva: [ 0, 30 ], two_factor_enabled: true).merge("X-Company-Id" => demo_company.id.to_s),
        as: :json

      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to eq(
        "clerk_error" => {
          "type" => "forbidden",
          "reason" => "reverification-error",
          "metadata" => {
            "reverification" => {
              "level" => "second_factor",
              "afterMinutes" => MfaPolicy::STEP_UP_MAX_AGE_MINUTES
            }
          }
        }
      )
      expect(ModuleSwitch.on?(demo_company, "hr.w4_digital")).to be(false)
    end
  end
end

RSpec.describe "EmployeeAppSwitch demo activation lock order", :postgres_concurrency do
  self.use_transactional_tests = false

  let!(:token) { SecureRandom.hex(4) }
  let!(:organization) { create(:organization, slug: "lock-order-org-#{token}", client_limit: 5) }
  let!(:live_company) { create(:company, organization: organization, name: "Lock Order Live Co") }
  let!(:org_admin) { create(:user, company: live_company, organization: organization, role: "org_admin", email: "lock-order-#{token}@example.test", clerk_id: "lock_order_admin_#{token}") }
  let!(:demo_company) do
    create(:company,
      organization: organization,
      name: "Lock Order Demo Co",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "lock-order-demo-#{SecureRandom.hex(4)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "lock-order-demo" })
  end

  before do
    TenantScope.with_company(demo_company.id) do
      ModuleSwitch.turn_on_for_demo!(demo_company, "hr.w4_summary", actor: org_admin, expected_id: nil)
      ModuleSwitch.turn_on_for_demo!(demo_company, "hr.w4_digital", actor: org_admin, expected_id: nil,
        checks: { "staff_script" => "Lock order test" })
      demo_company.client_operating_profiles.create!(
        effective_on: PayrollBusinessClock.today - 1.day,
        version: 1,
        offering: "payroll_service",
        hours_source: "manual",
        employee_portal_enabled: true,
        options: { "employee_portal" => { "features" => { "tax_forms" => true } } }
      )
      [ EmployeeAppSwitch::MASTER, EmployeeAppSwitch::TAX_FORMS ].each do |part|
        EmployeeAppActivation.activate!(company: demo_company, part: part, actor: org_admin, checks: [])
      end
    end
  end

  after do
    TenantScope.as_system(reason: "Remove lock-order concurrency fixtures") do
      connection = ActiveRecord::Base.connection
      connection.transaction do
        with_audit_log_owner_escape_hatch { AuditLog.where(organization_id: organization.id).delete_all }
        EmployeeAppClerkRevocation.where(organization_id: organization.id).delete_all
        connection.execute("ALTER TABLE employee_app_activations DISABLE TRIGGER employee_app_activations_immutable")
        EmployeeAppActivation.where(company_id: demo_company.id).delete_all
        connection.execute("ALTER TABLE employee_app_activations ENABLE TRIGGER employee_app_activations_immutable")
        ClientOperatingProfile.where(company_id: demo_company.id).delete_all
        connection.execute("ALTER TABLE company_module_switches DISABLE TRIGGER company_module_switches_close_once")
        CompanyModuleSwitch.where(company_id: demo_company.id).delete_all
        connection.execute("ALTER TABLE company_module_switches ENABLE TRIGGER company_module_switches_close_once")
        User.where(id: org_admin.id).delete_all
        Company.where(id: [ demo_company.id, live_company.id ]).delete_all
        Organization.where(id: organization.id).delete_all
      end
    end
  end

  it "serializes concurrent demo w4_requests activation and DemoStop on organization -> company without deadlocking" do
    previous_mfa = ENV["REQUIRE_MFA"]
    ENV["REQUIRE_MFA"] = "true"
    allow_any_instance_of(EmployeeAppSwitch::Readiness).to receive(:platform_checks).and_return([])
    allow(W4FormEdition).to receive(:offered_on).and_return([ W4FormEdition.fetch(2026) ])

    holding = Queue.new
    release = Queue.new
    stop_ready = Queue.new

    allow(EmployeeAppSwitch::ProfileWriter).to receive(:apply!).and_wrap_original do |original, **kwargs|
      result = original.call(**kwargs)
      if kwargs[:values].key?(EmployeeAppSwitch::W4_REQUESTS) && kwargs[:values][EmployeeAppSwitch::W4_REQUESTS] == true
        holding << true
        Timeout.timeout(10) { release.pop }
      end
      result
    end

    activator = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        TenantScope.with_company(demo_company.id) do
          EmployeeAppSwitch::Update.turn_on_w4_requests_for_demo!(
            company: Company.find(demo_company.id),
            actor: User.find(org_admin.id),
            reason: "Concurrent demo setup"
          )
        end
      end
    rescue StandardError => error
      holding << error
      raise
    end

    activation_signal = Timeout.timeout(10) { holding.pop }
    raise activation_signal if activation_signal.is_a?(Exception)

    stopper = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        stop_ready << conn.select_value("SELECT pg_backend_pid()")
        TenantScope.as_system(reason: "Concurrent emergency demo stop") do
          EmployeeAppSwitch::DemoStop.call(
            organization: Organization.find(organization.id),
            actor: User.find(org_admin.id),
            reason: "Emergency stop during activation"
          )
        end
      end
    end

    stop_pid = Timeout.timeout(10) { stop_ready.pop }
    # Wait until DemoStop is blocked waiting on the organization lock held FOR KEY SHARE by the activator.
    blocked = false
    100.times do
      blocked = ActiveRecord::Base.connection.select_value(
        ActiveRecord::Base.sanitize_sql_array([
          "SELECT wait_event_type = 'Lock' FROM pg_stat_activity WHERE pid = ?", stop_pid
        ])
      )
      break if blocked
      sleep 0.02
    end
    expect(blocked).to be(true)

    release << true
    expect { activator.value }.not_to raise_error
    expect { stopper.value }.not_to raise_error

    TenantScope.with_company(demo_company.id) do
      expect(EmployeeAppSwitch.switched_on_values(demo_company).values).to all(be(false))
    end
  ensure
    release << true if activator&.alive?
    ENV["REQUIRE_MFA"] = previous_mfa
  end

  it "serializes concurrent ModuleSwitch.turn_on_for_demo! and DemoStop on organization -> company without deadlocking" do
    holding = Queue.new
    release = Queue.new
    stop_ready = Queue.new

    allow(CompanyModuleSwitch).to receive(:create!).and_wrap_original do |original, *args, **kwargs|
      record = original.call(*args, **kwargs)
      if record.key == "hr.checklists"
        holding << true
        Timeout.timeout(10) { release.pop }
      end
      record
    end

    activator = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        TenantScope.with_company(demo_company.id) do
          ModuleSwitch.turn_on_for_demo!(
            Company.find(demo_company.id),
            "hr.checklists",
            actor: User.find(org_admin.id),
            expected_id: nil,
            reason: "Concurrent demo module setup"
          )
        end
      end
    end

    Timeout.timeout(10) { holding.pop }

    stopper = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        stop_ready << conn.select_value("SELECT pg_backend_pid()")
        TenantScope.as_system(reason: "Concurrent emergency demo stop during module switch") do
          EmployeeAppSwitch::DemoStop.call(
            organization: Organization.find(organization.id),
            actor: User.find(org_admin.id),
            reason: "Emergency stop during module switch"
          )
        end
      end
    end

    stop_pid = Timeout.timeout(10) { stop_ready.pop }
    blocked = false
    100.times do
      blocked = ActiveRecord::Base.connection.select_value(
        ActiveRecord::Base.sanitize_sql_array([
          "SELECT wait_event_type = 'Lock' FROM pg_stat_activity WHERE pid = ?", stop_pid
        ])
      )
      break if blocked
      sleep 0.02
    end
    expect(blocked).to be(true)

    release << true
    expect { activator.value }.not_to raise_error
    expect { stopper.value }.not_to raise_error

    TenantScope.with_company(demo_company.id) do
      expect(ModuleSwitch.on?(demo_company, "hr.checklists")).to be(true)
      expect(EmployeeAppSwitch.switched_on_values(demo_company).values).to all(be(false))
    end
  end
end
