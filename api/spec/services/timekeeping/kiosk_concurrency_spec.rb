# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Timekeeping::Kiosk revocation concurrency", type: :model do
  self.use_transactional_tests = false

  let!(:organization) { create(:organization, slug: "kiosk-conc-org-#{SecureRandom.hex(4)}") }
  let!(:company) do
    create(:company,
      organization: organization,
      name: "Kiosk Concurrency Demo",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "kiosk-conc-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "kiosk-conc" })
  end
  let!(:admin) { create(:user, role: :super_admin, organization: organization, company: company, email: "kiosk-conc-admin-#{SecureRandom.hex(4)}@example.com") }
  let!(:employee) { create(:employee, company: company, department: nil, first_name: "Ana", last_name: "Cruz") }

  after do
    ActiveRecord::Base.connection_pool.with_connection do |conn|
      conn.execute(<<~SQL)
        SET LOCAL row_security = off;
        ALTER TABLE timekeeping_clock_actions DISABLE TRIGGER ALL;
        ALTER TABLE timekeeping_punches DISABLE TRIGGER ALL;
        ALTER TABLE timekeeping_work_choice_records DISABLE TRIGGER ALL;
        ALTER TABLE timekeeping_shifts DISABLE TRIGGER ALL;
        ALTER TABLE timekeeping_kiosk_sessions DISABLE TRIGGER ALL;
        ALTER TABLE timekeeping_kiosk_worker_credentials DISABLE TRIGGER ALL;
        ALTER TABLE timekeeping_kiosk_devices DISABLE TRIGGER ALL;
        ALTER TABLE timekeeping_worker_assignment_sites DISABLE TRIGGER ALL;
        ALTER TABLE timekeeping_worker_assignment_categories DISABLE TRIGGER ALL;
        ALTER TABLE timekeeping_worker_assignments DISABLE TRIGGER ALL;
        ALTER TABLE timekeeping_clock_subjects DISABLE TRIGGER ALL;
        ALTER TABLE timekeeping_sites DISABLE TRIGGER ALL;
        ALTER TABLE company_module_switches DISABLE TRIGGER ALL;
        ALTER TABLE audit_logs DISABLE TRIGGER ALL;
        DELETE FROM timekeeping_work_choice_records WHERE company_id = #{company.id};
        DELETE FROM timekeeping_clock_actions WHERE company_id = #{company.id};
        DELETE FROM timekeeping_punches WHERE company_id = #{company.id};
        DELETE FROM timekeeping_shifts WHERE company_id = #{company.id};
        DELETE FROM timekeeping_kiosk_sessions WHERE company_id = #{company.id};
        DELETE FROM timekeeping_kiosk_worker_credentials WHERE company_id = #{company.id};
        DELETE FROM timekeeping_kiosk_devices WHERE company_id = #{company.id};
        DELETE FROM timekeeping_worker_assignment_sites WHERE company_id = #{company.id};
        DELETE FROM timekeeping_worker_assignment_categories WHERE company_id = #{company.id};
        DELETE FROM timekeeping_worker_assignments WHERE company_id = #{company.id};
        DELETE FROM timekeeping_clock_subjects WHERE company_id = #{company.id};
        DELETE FROM timekeeping_sites WHERE company_id = #{company.id};
        DELETE FROM audit_logs WHERE company_id = #{company.id};
        DELETE FROM company_module_switches WHERE company_id = #{company.id};
        DELETE FROM employee_compensation_changes WHERE company_id = #{company.id};
        DELETE FROM employee_status_events WHERE company_id = #{company.id};
        DELETE FROM employee_work_profiles WHERE company_id = #{company.id};
        DELETE FROM employee_wage_rates WHERE company_id = #{company.id};
        DELETE FROM employees WHERE company_id = #{company.id};
        DELETE FROM users WHERE id = #{admin.id};
        DELETE FROM companies WHERE id = #{company.id};
        DELETE FROM organizations WHERE id = #{organization.id};
        ALTER TABLE timekeeping_clock_actions ENABLE TRIGGER ALL;
        ALTER TABLE timekeeping_punches ENABLE TRIGGER ALL;
        ALTER TABLE timekeeping_work_choice_records ENABLE TRIGGER ALL;
        ALTER TABLE timekeeping_shifts ENABLE TRIGGER ALL;
        ALTER TABLE timekeeping_kiosk_sessions ENABLE TRIGGER ALL;
        ALTER TABLE timekeeping_kiosk_worker_credentials ENABLE TRIGGER ALL;
        ALTER TABLE timekeeping_kiosk_devices ENABLE TRIGGER ALL;
        ALTER TABLE timekeeping_worker_assignment_sites ENABLE TRIGGER ALL;
        ALTER TABLE timekeeping_worker_assignment_categories ENABLE TRIGGER ALL;
        ALTER TABLE timekeeping_worker_assignments ENABLE TRIGGER ALL;
        ALTER TABLE timekeeping_clock_subjects ENABLE TRIGGER ALL;
        ALTER TABLE timekeeping_sites ENABLE TRIGGER ALL;
        ALTER TABLE company_module_switches ENABLE TRIGGER ALL;
        ALTER TABLE audit_logs ENABLE TRIGGER ALL;
      SQL
    end
  end

  it "serializes concurrent device revocation and kiosk clock-in cleanly without deadlocks and refuses post-revocation retries" do
    kiosk = Timekeeping::Kiosk.new
    auth = ->(_locked) { admin }
    device_id = nil
    device_token = nil
    session_token = nil

    TenantScope.with_company(company.id) do
      ModuleSwitch.turn_on_for_demo!(company, Timekeeping::Kiosk::SWITCH_KEY, actor: admin, expected_id: nil)
      assignments = Timekeeping::Assignments.new
      site_id = assignments.create_site!(company: company, params: { name: "Clinic" }, authorize: auth)[:id]
      assignments.assign_worker!(
        company: company,
        employee_id: employee.id,
        params: { site_ids: [ site_id ], primary_site_id: site_id },
        authorize: auth
      )
      created = kiosk.create_device!(company: company, site_id: site_id, name: "Desk", authorize: auth)
      device_id = created[:device][:id].to_i
      paired = kiosk.pair_device!(company_id: company.id, device_id: device_id, pairing_code: created[:pairing_code])
      device_token = paired["device_token"]
      kiosk.configure_worker_credential!(company: company, employee_id: employee.id, worker_code: "CONC1", pin: "2468", authorize: auth)
      ses = kiosk.start_worker_session!(
        company_id: company.id,
        device_id: device_id,
        device_token: device_token,
        worker_code: "CONC1",
        pin: "2468"
      )
      session_token = ses["session_token"]
    end

    barrier = Queue.new
    results = {}

    t_revoke = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        barrier.pop
        TenantScope.with_company(company.id) do
          results[:revoke] = kiosk.revoke_device!(company: company, device_id: device_id, reason: "Immediate revoke", authorize: auth)
        end
      end
    rescue StandardError => e
      results[:revoke_error] = e
    end

    t_clock = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        barrier.pop
        TenantScope.with_company(company.id) do
          results[:clock] = kiosk.clock_in!(
            company_id: company.id,
            device_id: device_id,
            device_token: device_token,
            session_token: session_token,
            action_key: "conc-kiosk-in-1"
          )
        end
      end
    rescue StandardError => e
      results[:clock_error] = e
    end

    2.times { barrier.push(:go) }
    t_revoke.join
    t_clock.join

    expect(results[:revoke_error]).to be_nil
    expect(results[:revoke][:status]).to eq("revoked")

    # Either clock-in won the lock before revoke (201), OR revoke won first (UnauthorizedError). Never deadlock!
    if results[:clock_error]
      expect(results[:clock_error]).to be_a(Timekeeping::Kiosk::UnauthorizedError)
    else
      expect(results[:clock].status_code).to eq(201)
    end

    # After revocation commits, retrying the exact same action_key MUST be refused.
    expect do
      TenantScope.with_company(company.id) do
        kiosk.clock_in!(
          company_id: company.id,
          device_id: device_id,
          device_token: device_token,
          session_token: session_token,
          action_key: "conc-kiosk-in-1"
        )
      end
    end.to raise_error(Timekeeping::Kiosk::UnauthorizedError)
  end
end
