# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Timekeeping::Kiosk revocation concurrency", type: :model do
  include ActiveSupport::Testing::TimeHelpers

  self.use_transactional_tests = false

  def thread_wait_seconds = 10

  # Bounded join, so a stuck lock fails the example instead of hanging it.
  def join!(thread)
    raise "thread did not finish within #{thread_wait_seconds}s" unless thread.join(thread_wait_seconds)

    thread
  end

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

  before do
    @lock_holders = []
    @lock_waiters = []
  end

  after do
    Array(@lock_holders).each { |_thread, release| release << :release }
    (Array(@lock_holders).map(&:first) + Array(@lock_waiters)).each do |thread|
      next if thread.join(thread_wait_seconds)

      thread.kill
      join!(thread)
    rescue StandardError
      raise if thread.alive?
    end
  ensure
    # Everything the example made is committed, so it's deleted here even when
    # a thread failed. Another suite on the shared test database can take a
    # table lock this needs first; the statements run as one transaction, so
    # it rolls back whole and runs again rather than leave rows behind.
    cleanup_attempts = 0
    begin
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        conn.execute(<<~SQL)
          SET LOCAL lock_timeout = '5s';
          SET LOCAL row_security = off;
          ALTER TABLE timekeeping_kiosk_leaving_reports DISABLE TRIGGER ALL;
          ALTER TABLE timekeeping_kiosk_action_intent_reviews DISABLE TRIGGER ALL;
          ALTER TABLE timekeeping_kiosk_action_intents DISABLE TRIGGER ALL;
          ALTER TABLE timekeeping_shift_exceptions DISABLE TRIGGER ALL;
          ALTER TABLE timekeeping_clock_actions DISABLE TRIGGER ALL;
          ALTER TABLE timekeeping_punches DISABLE TRIGGER ALL;
          ALTER TABLE timekeeping_work_choice_records DISABLE TRIGGER ALL;
          ALTER TABLE timekeeping_breaks DISABLE TRIGGER ALL;
          ALTER TABLE timekeeping_shifts DISABLE TRIGGER ALL;
          ALTER TABLE timekeeping_kiosk_sessions DISABLE TRIGGER ALL;
          ALTER TABLE timekeeping_kiosk_lock_events DISABLE TRIGGER ALL;
          ALTER TABLE timekeeping_kiosk_settings DISABLE TRIGGER ALL;
          ALTER TABLE timekeeping_kiosk_worker_credentials DISABLE TRIGGER ALL;
          ALTER TABLE timekeeping_kiosk_devices DISABLE TRIGGER ALL;
          ALTER TABLE timekeeping_worker_assignment_sites DISABLE TRIGGER ALL;
          ALTER TABLE timekeeping_worker_assignment_categories DISABLE TRIGGER ALL;
          ALTER TABLE timekeeping_worker_assignments DISABLE TRIGGER ALL;
          ALTER TABLE timekeeping_clock_subjects DISABLE TRIGGER ALL;
          ALTER TABLE timekeeping_sites DISABLE TRIGGER ALL;
          ALTER TABLE company_module_switches DISABLE TRIGGER ALL;
          ALTER TABLE audit_logs DISABLE TRIGGER ALL;
          DELETE FROM timekeeping_kiosk_leaving_reports WHERE company_id = #{company.id};
          DELETE FROM timekeeping_kiosk_action_intent_reviews WHERE company_id = #{company.id};
          DELETE FROM timekeeping_kiosk_action_intents WHERE company_id = #{company.id};
          DELETE FROM timekeeping_shift_exceptions WHERE company_id = #{company.id};
          DELETE FROM timekeeping_work_choice_records WHERE company_id = #{company.id};
          DELETE FROM timekeeping_clock_actions WHERE company_id = #{company.id};
          DELETE FROM timekeeping_punches WHERE company_id = #{company.id};
          DELETE FROM timekeeping_breaks WHERE company_id = #{company.id};
          DELETE FROM timekeeping_shifts WHERE company_id = #{company.id};
          DELETE FROM timekeeping_kiosk_sessions WHERE company_id = #{company.id};
          DELETE FROM timekeeping_kiosk_lock_events WHERE company_id = #{company.id};
          DELETE FROM timekeeping_kiosk_settings WHERE company_id = #{company.id};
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
          ALTER TABLE timekeeping_kiosk_leaving_reports ENABLE TRIGGER ALL;
          ALTER TABLE timekeeping_kiosk_action_intent_reviews ENABLE TRIGGER ALL;
          ALTER TABLE timekeeping_kiosk_action_intents ENABLE TRIGGER ALL;
          ALTER TABLE timekeeping_shift_exceptions ENABLE TRIGGER ALL;
          ALTER TABLE timekeeping_clock_actions ENABLE TRIGGER ALL;
          ALTER TABLE timekeeping_punches ENABLE TRIGGER ALL;
          ALTER TABLE timekeeping_work_choice_records ENABLE TRIGGER ALL;
          ALTER TABLE timekeeping_breaks ENABLE TRIGGER ALL;
          ALTER TABLE timekeeping_shifts ENABLE TRIGGER ALL;
          ALTER TABLE timekeeping_kiosk_sessions ENABLE TRIGGER ALL;
          ALTER TABLE timekeeping_kiosk_lock_events ENABLE TRIGGER ALL;
          ALTER TABLE timekeeping_kiosk_settings ENABLE TRIGGER ALL;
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
    rescue ActiveRecord::Deadlocked, ActiveRecord::LockWaitTimeout
      cleanup_attempts += 1
      raise if cleanup_attempts >= 5

      retry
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
      KioskSpecHelpers.use_worker_code_and_pin!(company, actor: admin)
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
    @lock_waiters << t_revoke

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
    @lock_waiters << t_clock

    2.times { barrier.push(:go) }
    join!(t_revoke)
    join!(t_clock)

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

    before do
      @previous_report_on_exception = Thread.report_on_exception
      Thread.report_on_exception = false
    end

    after do
      travel_back
      Thread.report_on_exception = @previous_report_on_exception
    end

    def setup_signed_in_worker!
      TenantScope.with_company(company.id) do
        ModuleSwitch.turn_on_for_demo!(company, Timekeeping::Kiosk::SWITCH_KEY, actor: admin, expected_id: nil)
        KioskSpecHelpers.use_worker_code_and_pin!(company, actor: admin)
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
        { device_id: device_id, device_token: paired["device_token"], session_token: ses["session_token"],
          commit_grant: ses.dig("commit_grant", "token") }
      end
    end

    # The race between /failed and a late retry (spec 8.10, R4-B1d): both
    # lock the session row, then the intent row. Either the commit saves and
    # the intent is committed, or the commit gets 401 and the intent is
    # unresolved; never unresolved with a punch on the timecard.
    def race_commit_and_failure!(ids, key, at:)
      travel_to(at, with_usec: true)
      barrier = Queue.new
      results = {}
      commit = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          barrier.pop
          TenantScope.with_company(company.id) do
            results[:commit] = kiosk.clock_in!(company_id: company.id, device_id: ids[:device_id], device_token: ids[:device_token],
              session_token: nil, action_key: key, commit_grant: ids[:commit_grant])
          end
        end
      rescue StandardError => error
        results[:commit_error] = error
      end
      failed = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          barrier.pop
          TenantScope.with_company(company.id) do
            results[:failed] = kiosk.report_action_failed!(company_id: company.id, device_id: ids[:device_id],
              device_token: ids[:device_token], session_token: nil, commit_grant: ids[:commit_grant], action_key: key,
              kind: "clock_in", queued_ms: 0)
          end
        end
      rescue StandardError => error
        results[:failed_error] = error
      end
      @lock_waiters.push(commit, failed)
      2.times { barrier.push(:go) }
      join!(commit)
      join!(failed)
      travel_back
      results
    end

    it "settles a late commit and a failure report racing at the grant's expiry one way only" do
      ids = setup_signed_in_worker!
      intent_for = ->(key) { TenantScope.with_company(company.id) { TimekeepingKioskActionIntent.find_by!(action_key: key) } }
      grant_expiry = -> { TenantScope.with_company(company.id) { TimekeepingKioskSession.order(:id).last.commit_grant_expires_at } }
      notice = lambda do |key|
        TenantScope.with_company(company.id) do
          kiosk.record_action_intent!(company_id: company.id, device_id: ids[:device_id], device_token: ids[:device_token],
            session_token: ids[:session_token], action_key: key, kind: "clock_in", elapsed_ms: 0)
        end
      end

      # Inside the grant: the commit saves, and the report changes nothing.
      notice.call("race-live")
      results = race_commit_and_failure!(ids, "race-live", at: grant_expiry.call - 0.000001)
      expect(results[:failed_error]).to be_nil
      expect(results[:commit].status_code).to eq(201)
      expect(intent_for.call("race-live").outcome).to eq("committed")

      # At the expiry: the commit gets 401 and the report marks it unresolved.
      ses = TenantScope.with_company(company.id) do
        kiosk.start_worker_session!(company_id: company.id, device_id: ids[:device_id], device_token: ids[:device_token],
          worker_code: "CONC1", pin: "2468")
      end
      ids = ids.merge(session_token: ses["session_token"], commit_grant: ses.dig("commit_grant", "token"))
      notice.call("race-expired")
      results = race_commit_and_failure!(ids, "race-expired", at: grant_expiry.call)
      expect(results[:failed_error]).to be_nil
      expect(results[:commit_error]).to have_attributes(code: "kiosk_session_expired")
      expect(intent_for.call("race-expired").outcome).to eq("unresolved")
      TenantScope.with_company(company.id) do
        expect(TimekeepingClockAction.where(company_id: company.id, action_key: "race-expired")).to be_empty
        expect(TimekeepingShift.where(company_id: company.id).count).to eq(1)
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
    # A holder failure is raised here, or from its join after release.
    def hold_in_transaction(&block)
      ready = Queue.new
      release = Queue.new
      thread = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          TenantScope.with_company(company.id) do
            ActiveRecord::Base.transaction do
              block.call
              ready << [ :held ]
              release.pop
            end
          end
        end
      rescue StandardError => e
        ready << [ :failed, e ]
        raise
      end
      @lock_holders << [ thread, release ]
      state, error = ready.pop(timeout: thread_wait_seconds)
      raise "lock holder was not ready within #{thread_wait_seconds}s" if state.nil?
      raise error if state == :failed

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
      @lock_waiters << thread
      pid = pid_queue.pop(timeout: thread_wait_seconds)
      raise "request thread did not start within #{thread_wait_seconds}s" if pid.nil?

      [ thread, pid, outcome ]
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
      join!(holder)
      join!(punch)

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
      join!(holder)
      join!(disable)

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
      join!(holder)
      join!(punch)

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
      join!(holder)
      join!(punch)

      expect(outcome[:error]).to be_a(Timekeeping::Kiosk::UnauthorizedError)
      expect(outcome[:error].code).to eq("kiosk_device_expired")
    end

    def expire_device_at!(device_id, expires_at)
      ActiveRecord::Base.connection_pool.with_connection do |connection|
        connection.transaction do
          connection.execute("SET LOCAL row_security = off")
          connection.execute(
            "UPDATE timekeeping_kiosk_devices SET expires_at = #{connection.quote(expires_at)} WHERE id = #{Integer(device_id)}"
          )
        end
      end
    end

    def site_id_for(device_id)
      TenantScope.with_company(company.id) { TimekeepingKioskDevice.where(company_id: company.id).find(device_id).site_id }
    end

    it "refuses a pairing whose code expires while it waits on the site lock" do
      created = TenantScope.with_company(company.id) do
        ModuleSwitch.turn_on_for_demo!(company, Timekeeping::Kiosk::SWITCH_KEY, actor: admin, expected_id: nil)
        KioskSpecHelpers.use_worker_code_and_pin!(company, actor: admin)
        site_id = Timekeeping::Assignments.new.create_site!(company: company, params: { name: "Clinic" }, authorize: auth)[:id]
        kiosk.create_device!(company: company, site_id: site_id, name: "Desk", authorize: auth)
      end
      device_id = created[:device][:id].to_i
      pairing_expires_at = Time.zone.parse(created[:device][:pairing_expires_at])
      locked_site_id = site_id_for(device_id)
      holder, release = hold_in_transaction { TimekeepingSite.lock("FOR UPDATE").find(locked_site_id) }

      pairing, pid, outcome = start_punch do
        kiosk.pair_device!(company_id: company.id, device_id: device_id, pairing_code: created[:pairing_code])
      end
      wait_until_lock_blocked!(pid)
      travel_to(pairing_expires_at + 1.second, with_usec: true)
      release << :commit
      join!(holder)
      join!(pairing)

      expect(outcome[:result]).to be_nil
      expect(outcome[:error]).to be_a(Timekeeping::Kiosk::UnauthorizedError)
      expect(outcome[:error].code).to eq("pairing_code_expired")
      TenantScope.with_company(company.id) do
        device = TimekeepingKioskDevice.find(device_id)
        expect(device.status).to eq("pending_pairing")
        expect(device.device_token_digest).to be_nil
      end
    end

    it "refuses a device status check whose pairing expires while it waits on the site lock" do
      ids = setup_signed_in_worker!
      device_expires_at = Time.current.floor(6) + 30.seconds
      expire_device_at!(ids[:device_id], device_expires_at)
      locked_site_id = site_id_for(ids[:device_id])
      holder, release = hold_in_transaction { TimekeepingSite.lock("FOR UPDATE").find(locked_site_id) }

      status, pid, outcome = start_punch do
        kiosk.device_status(company_id: company.id, device_id: ids[:device_id], device_token: ids[:device_token])
      end
      wait_until_lock_blocked!(pid)
      travel_to(device_expires_at, with_usec: true)
      release << :commit
      join!(holder)
      join!(status)

      expect(outcome[:result]).to be_nil
      expect(outcome[:error]).to be_a(Timekeeping::Kiosk::UnauthorizedError)
      expect(outcome[:error].code).to eq("kiosk_device_expired")
    end

    it "does not count a wrong PIN when the device expires while waiting for the worker" do
      ids = setup_signed_in_worker!
      device_expires_at = Time.current.floor(6) + 30.seconds
      expire_device_at!(ids[:device_id], device_expires_at)
      locked_subject_id = subject_id
      holder, release = hold_in_transaction { TimekeepingClockSubject.lock("FOR UPDATE").find(locked_subject_id) }

      sign_in, pid, outcome = start_punch do
        kiosk.start_worker_session!(company_id: company.id, device_id: ids[:device_id], device_token: ids[:device_token],
          worker_code: "CONC1", pin: "0000")
      end
      wait_until_lock_blocked!(pid)
      travel_to(device_expires_at, with_usec: true)
      release << :commit
      join!(holder)
      join!(sign_in)

      expect(outcome[:error]).to be_a(Timekeeping::Kiosk::UnauthorizedError)
      expect(outcome[:error].code).to eq("kiosk_device_expired")
      TenantScope.with_company(company.id) do
        expect(TimekeepingKioskLockEvent.where(company_id: company.id)).to be_empty
        expect(TimekeepingKioskWorkerCredential.find_by!(employee_id: employee.id).failed_attempts).to eq(0)
      end
    end

    # Spec 6.2, "The limit holds under concurrency": the limit is 2 here so
    # the race needs only three workers; the 100 is proved in the request spec.
    it "serializes two PIN-only activations at the limit: the second sees the first and gets pin_only_size_limit" do
      stub_const("Timekeeping::KioskSettings::PIN_ONLY_LIMIT", 2)
      ben = create(:employee, company: company, department: nil, first_name: "Ben", last_name: "Santos")
      cara = create(:employee, company: company, department: nil, first_name: "Cara", last_name: "Diaz")
      TenantScope.with_company(company.id) do
        ModuleSwitch.turn_on_for_demo!(company, Timekeeping::Kiosk::SWITCH_KEY, actor: admin, expected_id: nil)
        kiosk.assign_worker_pin!(company: company, employee_id: employee.id, authorize: auth)
      end

      holder, release = hold_in_transaction { kiosk.assign_worker_pin!(company: company, employee_id: ben.id, authorize: auth) }
      second, pid, outcome = start_punch { kiosk.assign_worker_pin!(company: company, employee_id: cara.id, authorize: auth) }
      wait_until_lock_blocked!(pid)
      release << :commit
      join!(holder)
      join!(second)

      expect(outcome[:error]).to be_a(Timekeeping::Kiosk::ValidationError)
      expect(outcome[:error].code).to eq("pin_only_size_limit")
      expect(outcome[:error].details).to eq("active_count" => 2, "limit" => 2)
      TenantScope.with_company(company.id) do
        expect(TimekeepingKioskWorkerCredential.active.where(company_id: company.id).pluck(:employee_id))
          .to contain_exactly(employee.id, ben.id)
        # A reset at the limit never counts.
        expect(kiosk.assign_worker_pin!(company: company, employee_id: ben.id, authorize: auth)[:pin]).to match(/\A\d{6}\z/)
      end
    end

    it "makes a mode switch wait on the settings row a PIN assignment holds" do
      TenantScope.with_company(company.id) do
        ModuleSwitch.turn_on_for_demo!(company, Timekeeping::Kiosk::SWITCH_KEY, actor: admin, expected_id: nil)
        Timekeeping::KioskSettings.lock!(company)
      end
      holder, release = hold_in_transaction do
        TimekeepingKioskSetting.where(company_id: company.id).lock("FOR UPDATE").sole
      end
      switch, pid, outcome = start_punch do
        kiosk.update_settings!(company: company, identification_mode: "worker_code_and_pin", authorize: auth)
      end
      wait_until_lock_blocked!(pid)
      release << :commit
      join!(holder)
      join!(switch)

      expect(outcome[:error]).to be_nil
      expect(outcome[:result][:settings]).to include(identification_mode: "worker_code_and_pin")
    end

    it "serializes lockout counts on the company advisory lock across devices" do
      ids = setup_signed_in_worker!
      holder, release = hold_in_transaction { Timekeeping::KioskLockout.acquire!(company.id) }

      sign_in, pid, outcome = start_punch do
        kiosk.start_worker_session!(company_id: company.id, device_id: ids[:device_id], device_token: ids[:device_token],
          worker_code: "CONC1", pin: "0000")
      end
      wait_until_lock_blocked!(pid)
      TenantScope.with_company(company.id) do
        expect(TimekeepingKioskLockEvent.where(company_id: company.id)).to be_empty
      end
      release << :commit
      join!(holder)
      join!(sign_in)

      expect(outcome[:error]).to be_a(Timekeeping::Kiosk::UnauthorizedError)
      expect(outcome[:error].code).to eq("invalid_credentials")
      TenantScope.with_company(company.id) do
        expect(TimekeepingKioskLockEvent.where(company_id: company.id, kind: "failure").count).to eq(1)
      end
    end

    it "rolls back a sign-in whose device expires while closing the prior session waits on a staff PIN disable" do
      ids = setup_signed_in_worker!
      ben = create(:employee, company: company, department: nil, first_name: "Ben", last_name: "Santos")
      TenantScope.with_company(company.id) do
        site_id = site_id_for(ids[:device_id])
        Timekeeping::Assignments.new.assign_worker!(
          company: company,
          employee_id: ben.id,
          params: { site_ids: [ site_id ], primary_site_id: site_id },
          authorize: auth
        )
        kiosk.configure_worker_credential!(company: company, employee_id: ben.id, worker_code: "CONC2", pin: "1357", authorize: auth)
        kiosk.start_worker_session!(
          company_id: company.id, device_id: ids[:device_id], device_token: ids[:device_token], worker_code: "CONC2", pin: "1357"
        )
        # A prior wrong PIN for Ana, so a committed sign-in would visibly reset it.
        TimekeepingKioskWorkerCredential.where(company_id: company.id, employee_id: employee.id)
          .update_all(failed_attempts: 1, failed_window_started_at: Time.current)
      end
      device_expires_at = Time.current.floor(6) + 30.seconds
      expire_device_at!(ids[:device_id], device_expires_at)

      holder, release = hold_in_transaction do
        kiosk.disable_worker_credential!(company: company, employee_id: ben.id, authorize: auth)
      end

      sign_in, pid, outcome = start_punch do
        kiosk.start_worker_session!(
          company_id: company.id, device_id: ids[:device_id], device_token: ids[:device_token], worker_code: "CONC1", pin: "2468"
        )
      end
      wait_until_lock_blocked!(pid)
      travel_to(device_expires_at, with_usec: true)
      release << :commit
      join!(holder)
      join!(sign_in)

      expect(outcome[:result]).to be_nil
      expect(outcome[:error]).to be_a(Timekeeping::Kiosk::UnauthorizedError)
      expect(outcome[:error].code).to eq("kiosk_device_expired")
      TenantScope.with_company(company.id) do
        sessions = TimekeepingKioskSession.where(company_id: company.id, kiosk_device_id: ids[:device_id])
        expect(sessions.active.count).to eq(0)
        expect(sessions.where(employee_id: employee.id).count).to eq(1)
        expect(sessions.where(employee_id: ben.id).pick(:ended_reason)).to eq("credential_disabled")
        expect(TimekeepingKioskWorkerCredential.where(company_id: company.id, employee_id: employee.id).pick(:failed_attempts)).to eq(1)
      end
    end

    def extend_args(ids)
      { company_id: company.id, device_id: ids[:device_id], device_token: ids[:device_token], session_token: ids[:session_token] }
    end

    def session_row
      TenantScope.with_company(company.id) { TimekeepingKioskSession.where(company_id: company.id).order(:id).last }
    end

    # Spec 8.5, 11.3 B4a: extend takes the punch lock order, so it and a
    # credential disable serialize on the clock subject instead of deadlocking.
    it "runs an extend and a credential disable concurrently without a deadlock" do
      ids = setup_signed_in_worker!
      barrier = Queue.new
      results = {}
      threads = {
        extend: -> { kiosk.extend_worker_session!(**extend_args(ids)) },
        disable: -> { kiosk.disable_worker_credential!(company: company, employee_id: employee.id, authorize: auth) }
      }.map do |name, work|
        thread = Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            barrier.pop
            TenantScope.with_company(company.id) { results[name] = work.call }
          end
        rescue StandardError => e
          results[:"#{name}_error"] = e
        end
        @lock_waiters << thread
        thread
      end
      2.times { barrier << :go }
      threads.each { |thread| join!(thread) }

      expect(results[:disable_error]).to be_nil
      expect(results[:disable][:status]).to eq("disabled")
      if results[:extend_error]
        expect(results[:extend_error]).to be_a(Timekeeping::Kiosk::UnauthorizedError)
          .or be_a(Timekeeping::Kiosk::ForbiddenError)
      else
        expect(results[:extend]["ttl_seconds"]).to be_between(1, 120)
      end
      expect([ results[:extend_error], results[:disable_error] ].compact.map(&:class)).not_to include(ActiveRecord::Deadlocked)
      expect(session_row).to have_attributes(status: "revoked", session_token_digest: nil)
    end

    it "refuses an extend queued behind a committed credential disable" do
      ids = setup_signed_in_worker!
      holder, release = hold_in_transaction do
        kiosk.disable_worker_credential!(company: company, employee_id: employee.id, authorize: auth)
      end

      waiter, pid, outcome = start_punch { kiosk.extend_worker_session!(**extend_args(ids)) }
      wait_until_lock_blocked!(pid)
      release << :commit
      join!(holder)
      join!(waiter)

      expect(outcome[:error]).to be_a(Timekeeping::Kiosk::UnauthorizedError)
      expect(outcome[:error].code).to eq("kiosk_session_unauthorized")
      expect(session_row).to have_attributes(status: "revoked", ended_reason: "credential_disabled")
    end

    it "queues a credential disable behind an in-flight extend" do
      ids = setup_signed_in_worker!
      started_at = session_row.started_at
      extended = nil
      travel_to(started_at + 60.seconds, with_usec: true)
      holder, release = hold_in_transaction { extended = kiosk.extend_worker_session!(**extend_args(ids)) }

      disable, pid, outcome = start_punch do
        kiosk.disable_worker_credential!(company: company, employee_id: employee.id, authorize: auth)
      end
      wait_until_lock_blocked!(pid)
      release << :commit
      join!(holder)
      join!(disable)

      expect(extended["ttl_seconds"]).to eq(120)
      expect(outcome[:error]).to be_nil
      expect(session_row).to have_attributes(status: "revoked", ended_reason: "credential_disabled",
        expires_at: started_at + 3.minutes)
    end

    # Without a test transaction, the close is only visible if it committed
    # before the error was raised [R2-NB3, R4-SF3].
    {
      "a terminated worker" => [ "worker_ineligible", "revoked" ],
      "a disabled credential" => [ "worker_ineligible", "revoked" ],
      "a removed site assignment" => [ "site_access_denied", "revoked" ],
      "an expired session" => [ "kiosk_session_expired", "expired" ]
    }.each do |label, (code, status)|
      it "commits the session close when extend fails for #{label}" do
        ids = setup_signed_in_worker!
        TenantScope.with_company(company.id) do
          case label
          when "a terminated worker"
            employee.update_columns(termination_date: PayrollBusinessClock.today)
          when "a disabled credential"
            TimekeepingKioskWorkerCredential.find_by!(employee_id: employee.id)
              .update!(status: "disabled", disabled_at: Time.current, disabled_by_user: admin)
          when "a removed site assignment"
            assignments = Timekeeping::Assignments.new
            other_site = assignments.create_site!(company: company, params: { name: "Annex" }, authorize: auth)[:id]
            assignments.assign_worker!(company: company, employee_id: employee.id,
              params: { site_ids: [ other_site ], primary_site_id: other_site }, authorize: auth)
          when "an expired session"
            travel_to(session_row.expires_at, with_usec: true)
          end
        end

        expect do
          TenantScope.with_company(company.id) { kiosk.extend_worker_session!(**extend_args(ids)) }
        end.to raise_error(Timekeeping::Kiosk::Error) { |error| expect(error.code).to eq(code) }

        ActiveRecord::Base.connection_pool.with_connection do
          expect(session_row).to have_attributes(status: status, ended_reason: "extend_revalidation_failed",
            session_token_digest: nil, ended_at: be_present)
        end
      end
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
      join!(holder)
      join!(punch)

      expect(outcome[:error]).to be_a(Timekeeping::Kiosk::UnauthorizedError)
      expect(outcome[:error].code).to eq("kiosk_session_expired")
      TenantScope.with_company(company.id) { expect(TimekeepingShift.find(shift_id).status).to eq("working") }
    end

    # Production, Dec 10: the tablet sends /actions/intent and the punch on the
    # same tap. The notice locked the session row, then its intent insert's
    # foreign key waited on the clock subject, which the punch held FOR UPDATE
    # while it waited on the session row: a deadlock. The held session row
    # forces that order every run: the notice queues on it first, the punch
    # takes the subject and queues behind it.
    it "settles an intent notice and the punch it names without a deadlock" do
      ids = setup_signed_in_worker!
      shift_id, break_id = TenantScope.with_company(company.id) do
        kiosk.clock_in!(**punch_args(ids, "dl-in-1"))
        brk = kiosk.start_break!(**punch_args(ids, "dl-bs-1"), break_type: "unpaid_meal").payload.fetch("break")
        [ TimekeepingShift.where(company_id: company.id).active.pick(:id), brk.fetch("id") ]
      end
      session_id = TenantScope.with_company(company.id) { TimekeepingKioskSession.where(company_id: company.id).active.pick(:id) }
      holder, release = hold_in_transaction { TimekeepingKioskSession.lock("FOR UPDATE").find(session_id) }

      notice, notice_pid, notice_outcome = start_punch do
        kiosk.record_action_intent!(company_id: company.id, device_id: ids[:device_id], device_token: ids[:device_token],
          session_token: ids[:session_token], action_key: "dl-be-1", kind: "break_end_clock_out", elapsed_ms: 0)
      end
      wait_until_lock_blocked!(notice_pid)
      punch, punch_pid, punch_outcome = start_punch do
        kiosk.end_break!(**punch_args(ids, "dl-be-1"), shift_id: shift_id, break_id: break_id, clock_out: true)
      end
      wait_until_lock_blocked!(punch_pid)
      release << :commit
      join!(holder)
      join!(notice)
      join!(punch)

      expect(notice_outcome[:error]).to be_nil
      expect(punch_outcome[:error]).to be_nil
      expect(punch_outcome[:result].status_code).to eq(200)
      TenantScope.with_company(company.id) do
        intent = TimekeepingKioskActionIntent.find_by!(company_id: company.id, action_key: "dl-be-1")
        expect(intent).to have_attributes(created_by: "notice", outcome: "committed")
        expect(TimekeepingShift.find(shift_id).status).not_to eq("working")
      end
    end
  end
end
