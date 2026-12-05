# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Timekeeping::Kiosk revocation concurrency", type: :model do
  include ActiveSupport::Testing::TimeHelpers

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

  describe "deterministic lock waits" do
    let(:kiosk) { Timekeeping::Kiosk.new }
    let(:auth) { ->(_locked) { admin } }

    before { Thread.report_on_exception = false }
    after do
      Thread.report_on_exception = true
      travel_back
    end

    def setup_signed_in_worker!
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
        kiosk.configure_worker_credential!(company: company, employee_id: employee.id, worker_code: "CONC1", pin: "2468", authorize: auth)
        ses = kiosk.start_worker_session!(
          company_id: company.id, device_id: device_id, device_token: paired["device_token"], worker_code: "CONC1", pin: "2468"
        )
        { device_id: device_id, device_token: paired["device_token"], session_token: ses["session_token"] }
      end
    end

    def punch_args(ids, key)
      { company_id: company.id, device_id: ids[:device_id], device_token: ids[:device_token],
        session_token: ids[:session_token], action_key: key }
    end

    def subject_id
      TenantScope.with_company(company.id) { TimekeepingClockSubject.where(company_id: company.id, employee_id: employee.id).pick(:id) }
    end

    # Runs the block in its own transaction on its own connection and keeps
    # that transaction (and its row locks) open until the returned queue is fed.
    def hold_in_transaction(&block)
      ready = Queue.new
      release = Queue.new
      thread = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          TenantScope.with_company(company.id) do
            ActiveRecord::Base.transaction do
              block.call
              ready << :held
              release.pop
            end
          end
        end
      end
      ready.pop
      [ thread, release ]
    end

    def start_punch(&block)
      pid_queue = Queue.new
      outcome = {}
      thread = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do |connection|
          pid_queue << connection.select_value("SELECT pg_backend_pid()")
          TenantScope.with_company(company.id) { outcome[:result] = block.call }
        end
      rescue StandardError => e
        outcome[:error] = e
      end
      [ thread, pid_queue.pop, outcome ]
    end

    def wait_until_lock_blocked!(pid)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10
      loop do
        blocked = ActiveRecord::Base.connection_pool.with_connection do |connection|
          connection.select_value("SELECT wait_event_type = 'Lock' FROM pg_stat_activity WHERE pid = #{Integer(pid)}")
        end
        return if blocked
        raise "punch never waited on a row lock" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

        sleep 0.02
      end
    end

    it "refuses a punch queued behind a committed credential disable, and its replay" do
      ids = setup_signed_in_worker!
      holder, release = hold_in_transaction do
        kiosk.disable_worker_credential!(company: company, employee_id: employee.id, authorize: auth)
      end

      punch, pid, outcome = start_punch { kiosk.clock_in!(**punch_args(ids, "queued-in-1")) }
      wait_until_lock_blocked!(pid)
      release << :commit
      holder.join
      punch.join

      expect(outcome[:result]).to be_nil
      expect(outcome[:error]).to be_a(Timekeeping::Kiosk::UnauthorizedError).or be_a(Timekeeping::Kiosk::ForbiddenError)
      expect do
        TenantScope.with_company(company.id) { kiosk.clock_in!(**punch_args(ids, "queued-in-1")) }
      end.to raise_error(Timekeeping::Kiosk::Error)
      TenantScope.with_company(company.id) do
        expect(TimekeepingPunch.where(company_id: company.id).count).to eq(0)
        expect(TimekeepingClockAction.where(company_id: company.id).count).to eq(0)
      end
    end

    it "queues a credential disable behind an in-flight punch, then refuses that punch's replay" do
      ids = setup_signed_in_worker!
      punch_result = nil
      holder, release = hold_in_transaction { punch_result = kiosk.clock_in!(**punch_args(ids, "first-in-1")) }

      disable, pid, outcome = start_punch do
        kiosk.disable_worker_credential!(company: company, employee_id: employee.id, authorize: auth)
      end
      wait_until_lock_blocked!(pid)
      release << :commit
      holder.join
      disable.join

      expect(punch_result.status_code).to eq(201)
      expect(outcome[:error]).to be_nil
      expect(outcome[:result][:status]).to eq("disabled")
      expect do
        TenantScope.with_company(company.id) { kiosk.clock_in!(**punch_args(ids, "first-in-1")) }
      end.to raise_error(Timekeeping::Kiosk::Error)
    end

    it "refuses a punch whose session expires while it waits on the worker lock" do
      ids = setup_signed_in_worker!
      expires_at = TenantScope.with_company(company.id) { TimekeepingKioskSession.where(company_id: company.id).active.pick(:expires_at) }
      locked_subject_id = subject_id
      holder, release = hold_in_transaction { TimekeepingClockSubject.lock("FOR UPDATE").find(locked_subject_id) }

      punch, pid, outcome = start_punch { kiosk.clock_in!(**punch_args(ids, "late-in-1")) }
      wait_until_lock_blocked!(pid)
      travel_to(expires_at, with_usec: true)
      release << :commit
      holder.join
      punch.join

      expect(outcome[:error]).to be_a(Timekeeping::Kiosk::UnauthorizedError)
      expect(outcome[:error].code).to eq("kiosk_session_expired")
      TenantScope.with_company(company.id) { expect(TimekeepingShift.where(company_id: company.id).count).to eq(0) }
    end

    it "refuses a punch whose device pairing expires while it waits on the worker lock" do
      ids = setup_signed_in_worker!
      device_expires_at = Time.current.floor(6) + 30.seconds
      ActiveRecord::Base.connection_pool.with_connection do |connection|
        connection.transaction do
          connection.execute("SET LOCAL row_security = off")
          connection.execute(
            "UPDATE timekeeping_kiosk_devices SET expires_at = #{connection.quote(device_expires_at)} WHERE id = #{Integer(ids[:device_id])}"
          )
        end
      end
      locked_subject_id = subject_id
      holder, release = hold_in_transaction { TimekeepingClockSubject.lock("FOR UPDATE").find(locked_subject_id) }

      punch, pid, outcome = start_punch { kiosk.clock_in!(**punch_args(ids, "late-device-in-1")) }
      wait_until_lock_blocked!(pid)
      travel_to(device_expires_at, with_usec: true)
      release << :commit
      holder.join
      punch.join

      expect(outcome[:error]).to be_a(Timekeeping::Kiosk::UnauthorizedError)
      expect(outcome[:error].code).to eq("kiosk_device_expired")
    end

    it "refuses a clock-out whose session expires while it waits on the shift lock" do
      ids = setup_signed_in_worker!
      TenantScope.with_company(company.id) { kiosk.clock_in!(**punch_args(ids, "shift-in-1")) }
      expires_at = TenantScope.with_company(company.id) { TimekeepingKioskSession.where(company_id: company.id).active.pick(:expires_at) }
      shift_id = TenantScope.with_company(company.id) { TimekeepingShift.where(company_id: company.id).active.pick(:id) }
      holder, release = hold_in_transaction { TimekeepingShift.lock("FOR UPDATE").find(shift_id) }

      punch, pid, outcome = start_punch { kiosk.clock_out!(**punch_args(ids, "late-out-1")) }
      wait_until_lock_blocked!(pid)
      travel_to(expires_at, with_usec: true)
      release << :commit
      holder.join
      punch.join

      expect(outcome[:error]).to be_a(Timekeeping::Kiosk::UnauthorizedError)
      expect(outcome[:error].code).to eq("kiosk_session_expired")
      TenantScope.with_company(company.id) { expect(TimekeepingShift.find(shift_id).status).to eq("working") }
    end
  end
end
