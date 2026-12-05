# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Timekeeping kiosk RLS isolation", :rls, type: :model do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:company_a) do
    create(:company,
      name: "Kiosk RLS Demo A",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "kiosk-rls-demo-a-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "kiosk-rls-a" })
  end
  let!(:company_b) do
    create(:company,
      name: "Kiosk RLS Demo B",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "kiosk-rls-demo-b-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "kiosk-rls-b" })
  end
  let!(:admin_a) { create(:user, role: :org_admin, organization: company_a.organization, company: company_a) }
  let!(:employee_a) do
    TenantScope.as_system(reason: "Fixture") { create(:employee, company: company_a) }
  end

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    enforce_as_runtime_role!
  end

  it "registers all three kiosk tables as direct-protected in RlsTables" do
    %w[
      timekeeping_kiosk_devices
      timekeeping_kiosk_worker_credentials
      timekeeping_kiosk_sessions
    ].each do |table|
      expect(RlsTables::RLS_PROTECTED_TABLES).to include(table)
      expect(RlsTables::RLS_PARENT_PROTECTED_TABLES).not_to have_key(table)
    end
  end

  it "isolates kiosk devices, credentials, and sessions by company_id and enforces lifecycle immutability under RLS" do
    kiosk = Timekeeping::Kiosk.new
    records = TenantScope.with_company(company_a.id) do
      ModuleSwitch.turn_on_for_demo!(
        company_a,
        Timekeeping::Kiosk::SWITCH_KEY,
        actor: admin_a,
        expected_id: nil
      )

      assignments = Timekeeping::Assignments.new
      auth = ->(_locked) { admin_a }
      site_id = assignments.create_site!(company: company_a, params: { name: "Main Clinic" }, authorize: auth)[:id]
      assignments.assign_worker!(
        company: company_a,
        employee_id: employee_a.id,
        params: { site_ids: [ site_id ], primary_site_id: site_id },
        authorize: auth
      )

      created = kiosk.create_device!(company: company_a, site_id: site_id, name: "Lobby", authorize: auth)
      device_id = created[:device][:id].to_i
      paired = kiosk.pair_device!(company_id: company_a.id, device_id: device_id, pairing_code: created[:pairing_code])
      kiosk.configure_worker_credential!(
        company: company_a,
        employee_id: employee_a.id,
        worker_code: "RLS101",
        pin: "4321",
        authorize: auth
      )
      ses = kiosk.start_worker_session!(
        company_id: company_a.id,
        device_id: device_id,
        device_token: paired["device_token"],
        worker_code: "RLS101",
        pin: "4321"
      )
      kiosk.clock_in!(
        company_id: company_a.id,
        device_id: device_id,
        device_token: paired["device_token"],
        session_token: ses["session_token"],
        action_key: "rls-kiosk-in-1"
      )

      device = TimekeepingKioskDevice.sole
      cred = TimekeepingKioskWorkerCredential.sole
      session = TimekeepingKioskSession.sole

      # Lifecycle triggers prevent deletion under enforced RLS.
      [ device, cred, session ].each do |record|
        expect do
          ActiveRecord::Base.transaction(requires_new: true) { record.delete }
        end.to raise_error(ActiveRecord::StatementInvalid, /cannot be deleted/)
      end

      { device_id: device.id, cred_id: cred.id, session_id: session.id }
    end

    # Cross-tenant company_b sees zero records from company_a.
    TenantScope.with_company(company_b.id) do
      expect(TimekeepingKioskDevice.where(id: records[:device_id])).to be_empty
      expect(TimekeepingKioskWorkerCredential.where(id: records[:cred_id])).to be_empty
      expect(TimekeepingKioskSession.where(id: records[:session_id])).to be_empty
    end

    # Missing tenant scope raises MissingContextError.
    expect { TimekeepingKioskDevice.limit(1).load }.to raise_error(TenantScope::MissingContextError, /timekeeping_kiosk_devices/)
    expect { TimekeepingKioskWorkerCredential.limit(1).load }.to raise_error(TenantScope::MissingContextError, /timekeeping_kiosk_worker_credentials/)
    expect { TimekeepingKioskSession.limit(1).load }.to raise_error(TenantScope::MissingContextError, /timekeeping_kiosk_sessions/)
  end
end
