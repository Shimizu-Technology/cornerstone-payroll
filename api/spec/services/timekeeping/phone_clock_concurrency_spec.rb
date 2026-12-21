# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe "Timekeeping phone clock concurrency and lock order", :postgres_concurrency do
  include ActiveSupport::Testing::TimeHelpers

  self.use_transactional_tests = false

  let!(:token) { SecureRandom.hex(4) }
  let!(:organization) { create(:organization, slug: "tk-conc-org-#{token}", client_limit: 5) }
  let!(:company) do
    create(:company,
      organization: organization,
      name: "Clock Concurrency Demo #{token}",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "tk-conc-demo-#{token}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "tk-conc-demo-#{token}" })
  end
  let!(:admin) { create(:user, role: :org_admin, company: company, organization: organization, email: "tk-admin-#{token}@example.test", clerk_id: "tk_admin_#{token}") }
  let!(:employee) { create(:employee, company: company, department: nil, hire_date: Date.new(2026, 1, 1)) }
  let!(:worker_email) { "tk-worker-#{token}@demo-clock.example" }
  let!(:worker) { create(:user, role: :portal_employee, company: company, organization: organization, email: worker_email, clerk_id: "tk_worker_#{token}") }
  let!(:link) { EmployeeAccountLink.create!(company: company, employee: employee, user: worker, status: "active") }

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = worker_email
    example.run
  ensure
    ENV[DemoOutbound::ENV_KEY] = saved
  end

  before do
    prepare_demo_enforcement!
    EmployeeAppSwitch::Enforcement.reset_cache!
    TenantScope.with_company(company.id) do
      company.client_operating_profiles.create!(
        effective_on: PayrollBusinessClock.today,
        version: 1,
        offering: "payroll_service",
        hours_source: "manual",
        employee_portal_enabled: true,
        options: { subdomain_enabled: true }
      )
      activate_employee_app!(company, actor: admin)
      ModuleSwitch.turn_on_for_demo!(
        company,
        Timekeeping::PhoneClock::SWITCH_KEY,
        actor: admin,
        expected_id: nil
      )
    end
  end

  def prepare_demo_enforcement!
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
  end

  # With go:, the thread checks out its connection and reports its backend
  # pid, then waits to start. Examples that hold a lock start these threads
  # first, so a slow checkout never counts against the hold.
  # Every Timeout in this file is a hang guard, never the synchronization:
  # threads coordinate through queues. A loaded CI runner can take many
  # seconds for a connection checkout or a request, so the guard is generous.
  def safety_timeout = 60

  def clock_thread_in_company(ready = Queue.new, go: nil, &operation)
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |connection|
        ready << connection.select_value("SELECT pg_backend_pid()")
        Timeout.timeout(safety_timeout) { go.pop } if go
        TenantScope.with_company(company.id, &operation)
      end
    end
  end

  def join_fixture_threads(*threads)
    stalled = threads.compact.reject do |thread|
      thread.join(safety_timeout)
    rescue StandardError
      # The example checks thread errors through #value. Still join the other
      # threads before the committed fixture teardown starts.
      !thread.alive?
    end
    stalled.each { |thread| thread.kill.join(5) }
    raise "Clock fixture thread did not finish" if stalled.any?
  end

  after do
    TenantScope.as_system(reason: "Remove only this concurrency spec's committed fixtures") do
      connection = ActiveRecord::Base.connection
      connection.transaction do
        triggers = [
          [ "timekeeping_shift_attendances", "timekeeping_shift_attendances_append_only" ],
          [ "timekeeping_clock_actions", "timekeeping_clock_actions_append_only" ],
          [ "timekeeping_punches", "timekeeping_punches_append_only" ],
          [ "timekeeping_shifts", "timekeeping_shifts_lifecycle" ],
          [ "timekeeping_clock_subjects", "timekeeping_clock_subjects_lifecycle" ],
          [ "employee_app_activations", "employee_app_activations_immutable" ],
          [ "company_module_switches", "company_module_switches_close_once" ]
        ]
        triggers.each do |table, trigger|
          connection.execute("ALTER TABLE #{table} DISABLE TRIGGER #{trigger}")
        end

        with_audit_log_owner_escape_hatch { AuditLog.where(organization_id: organization.id).delete_all }
        EmployeeAppClerkRevocation.where(organization_id: organization.id).delete_all
        TimekeepingShiftAttendance.where(company_id: company.id).delete_all
        TimekeepingClockAction.where(company_id: company.id).delete_all
        TimekeepingPunch.where(company_id: company.id).delete_all
        TimekeepingShift.where(company_id: company.id).delete_all
        TimekeepingClockSubject.where(company_id: company.id).delete_all
        EmployeeStatusEvent.where(company_id: company.id).delete_all
        EmployeeAccountLink.where(company_id: company.id).delete_all
        EmployeeAppActivation.where(company_id: company.id).delete_all
        ClientOperatingProfile.where(company_id: company.id).delete_all
        EmployeeCompensationChange.where(company_id: company.id).delete_all
        Employee.where(company_id: company.id).delete_all
        CompanyModuleSwitch.where(company_id: company.id).delete_all

        triggers.each do |table, trigger|
          connection.execute("ALTER TABLE #{table} ENABLE TRIGGER #{trigger}")
        end

        User.where(id: [ admin.id, worker.id ]).delete_all
        Company.where(id: company.id).delete_all
        Organization.where(id: organization.id).delete_all
      end
    end
  end

  def service_for_worker
    fresh_link = EmployeeAccountLink.find(link.id)
    fresh_user = User.find(worker.id)
    Timekeeping::PhoneClock.new(context: fresh_link, actor: fresh_user, link: fresh_link)
  end

  # Polls pg_stat_activity until the backend waits on a lock. The deadline is
  # wall-clock time, not a count of polls, so a slow CI query doesn't shorten
  # it.
  def wait_for_lock_wait(pid, within: 30)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + within
    loop do
      blocked = ActiveRecord::Base.connection.select_value(
        ActiveRecord::Base.sanitize_sql_array([
          "SELECT wait_event_type = 'Lock' FROM pg_stat_activity WHERE pid = ?", pid
        ])
      )
      return true if blocked
      return false if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep 0.02
    end
  end

  def run_parallel(&block)
    barrier = Queue.new
    go = Queue.new
    threads = 2.times.map do |index|
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          barrier << index
          Timeout.timeout(safety_timeout) { go.pop }
          TenantScope.with_company(company.id) { block.call(index) }
        end
      end
    end

    2.times { Timeout.timeout(safety_timeout) { barrier.pop } }
    2.times { go << true }
    Timeout.timeout(safety_timeout) { threads.map(&:value) }
  ensure
    2.times { go << true }
    threads&.each { |thread| Timeout.timeout(safety_timeout) { thread.join } }
  end

  it "deduplicates parallel clock-in requests sharing one action_key even on first-ever subject creation" do
    results = run_parallel do |_index|
      service_for_worker.clock_in!(action_key: "ck-parallel-same")
    end

    expect(results.map(&:status_code)).to eq([ 201, 201 ])
    expect(results.map(&:replayed)).to contain_exactly(false, true)
    expect(results.first.payload).to eq(results.second.payload)

    TenantScope.with_company(company.id) do
      expect(TimekeepingClockSubject.where(company_id: company.id).count).to eq(1)
      expect(TimekeepingShift.where(company_id: company.id).count).to eq(1)
      expect(TimekeepingPunch.where(company_id: company.id).count).to eq(1)
      expect(TimekeepingClockAction.where(company_id: company.id).count).to eq(1)
    end
  end

  it "keeps exactly one active shift under parallel conflicting clock-in starts and preserves the rejected outcome across clock-out" do
    outcomes = run_parallel do |index|
      result = service_for_worker.clock_in!(action_key: "ck-parallel-diff-#{index}")
      [ result.status_code, "ck-parallel-diff-#{index}", result.payload["code"] ]
    end

    expect(outcomes.map(&:first)).to contain_exactly(201, 409)
    conflict_key, conflict_code = outcomes.find { |status, _, _| status == 409 }[1, 2]
    expect(conflict_code).to eq("already_clocked_in")

    TenantScope.with_company(company.id) do
      expect(TimekeepingShift.where(company_id: company.id).active.count).to eq(1)
      expect(TimekeepingPunch.where(company_id: company.id).count).to eq(1)
      expect(TimekeepingClockAction.where(company_id: company.id, outcome_kind: "succeeded").count).to eq(1)
      expect(TimekeepingClockAction.where(company_id: company.id, outcome_kind: "rejected").count).to eq(1)

      # Clock out with a new key, then replay the lost conflicting key: it must stay 409 without creating a new shift.
      out_result = service_for_worker.clock_out!(action_key: "ck-parallel-out")
      expect(out_result.status_code).to eq(200)

      replayed_conflict = service_for_worker.clock_in!(action_key: conflict_key)
      expect(replayed_conflict.status_code).to eq(409)
      expect(replayed_conflict.replayed).to be(true)
      expect(replayed_conflict.payload["code"]).to eq("already_clocked_in")
      expect(TimekeepingShift.where(company_id: company.id).count).to eq(1)
      expect(TimekeepingPunch.where(company_id: company.id).count).to eq(2)
    end
  end

  it "serializes phone clock writes with ModuleSwitch.turn_off! without deadlocking" do
    switch_id = TenantScope.with_company(company.id) do
      CompanyModuleSwitch.open.find_by!(company: company, key: Timekeeping::PhoneClock::SWITCH_KEY).id
    end

    outcomes = run_parallel do |index|
      if index == 0
        begin
          [ :clock_in, service_for_worker.clock_in!(action_key: "ck-race-off") ]
        rescue ModuleSwitch::Off
          [ :clock_in_refused_off, nil ]
        end
      else
        ModuleSwitch.turn_off!(
          Company.find(company.id),
          Timekeeping::PhoneClock::SWITCH_KEY,
          actor: User.find(admin.id),
          expected_id: switch_id,
          reason: "Race test switch-off"
        )
        [ :turned_off, nil ]
      end
    end

    expect(outcomes.map(&:first)).to include(:turned_off)
    clock_outcome = outcomes.find { |kind, _| kind != :turned_off }
    expect(%i[clock_in clock_in_refused_off]).to include(clock_outcome.first)

    TenantScope.with_company(company.id) do
      expected_shifts = clock_outcome.first == :clock_in ? 1 : 0
      expect(TimekeepingShift.where(company_id: company.id).count).to eq(expected_shifts)
      expect(ModuleSwitch.on?(company, Timekeeping::PhoneClock::SWITCH_KEY)).to eq(false)
    end
  end

  it "serializes EmployeeLinks::Revoke against a waiting new clock-in so revocation blocks punches without deadlocking" do
    revoke_holding = Queue.new
    revoke_release = Queue.new
    worker_ready = Queue.new

    allow(EmployeeLinks::Close).to receive(:revoke!).and_wrap_original do |original, *args, **kwargs|
      result = original.call(*args, **kwargs)
      revoke_holding << true
      Timeout.timeout(safety_timeout) { revoke_release.pop }
      result
    end

    revoker = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        TenantScope.with_company(company.id) do
          EmployeeLinks::Revoke.call(
            link: EmployeeAccountLink.find(link.id),
            actor: User.find(admin.id),
            reason: "Concurrent link revocation"
          )
        end
      end
    rescue StandardError => error
      revoke_holding << error
      raise
    end

    signal = Timeout.timeout(safety_timeout) { revoke_holding.pop }
    raise signal if signal.is_a?(Exception)

    worker_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        worker_ready << conn.select_value("SELECT pg_backend_pid()")
        TenantScope.with_company(company.id) do
          service_for_worker.clock_in!(action_key: "ck-race-revoked-new")
        end
      end
    end

    worker_pid = Timeout.timeout(safety_timeout) { worker_ready.pop }
    expect(wait_for_lock_wait(worker_pid)).to be(true)

    revoke_release << true
    expect { revoker.value }.not_to raise_error
    expect { worker_thread.value }.to raise_error(Timekeeping::PhoneClock::AuthorizationError)

    TenantScope.with_company(company.id) do
      expect(TimekeepingShift.where(company_id: company.id).count).to eq(0)
      expect(TimekeepingPunch.where(company_id: company.id).count).to eq(0)
      expect(EmployeeAccountLink.find(link.id)).to be_revoked
    end
  ensure
    revoke_release << true if revoker&.alive?
    join_fixture_threads(revoker, worker_thread)
  end

  it "serializes EmployeeLinks::Revoke against a cached retry so revocation cannot commit mid-wait and revoked retries are refused" do
    # First: worker records a valid clock-in so a cached action outcome exists.
    TenantScope.with_company(company.id) do
      result = service_for_worker.clock_in!(action_key: "ck-race-revoked-replay")
      expect(result.status_code).to eq(201)
    end

    # Interleaving 1: worker holds authorization locks during a replay; Revoke must wait until the worker commits (no mid-wait commit).
    worker_holding = Queue.new
    worker_release = Queue.new
    revoker_ready = Queue.new

    allow_any_instance_of(Timekeeping::PhoneClock).to receive(:replay_or_conflict!).and_wrap_original do |original, *args|
      worker_holding << true
      Timeout.timeout(safety_timeout) { worker_release.pop }
      original.call(*args)
    end

    replay_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        TenantScope.with_company(company.id) do
          service_for_worker.clock_in!(action_key: "ck-race-revoked-replay")
        end
      end
    rescue StandardError => error
      worker_holding << error
      raise
    end

    signal = Timeout.timeout(safety_timeout) { worker_holding.pop }
    raise signal if signal.is_a?(Exception)

    revoker_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        revoker_ready << conn.select_value("SELECT pg_backend_pid()")
        TenantScope.with_company(company.id) do
          EmployeeLinks::Revoke.call(
            link: EmployeeAccountLink.find(link.id),
            actor: User.find(admin.id),
            reason: "Revoke while replay holds locks"
          )
        end
      end
    end

    revoker_pid = Timeout.timeout(safety_timeout) { revoker_ready.pop }
    expect(wait_for_lock_wait(revoker_pid)).to be(true)

    worker_release << true
    replay_result = replay_thread.value
    expect(replay_result.replayed).to be(true)
    expect { revoker_thread.value }.not_to raise_error

    # Interleaving 2: once revocation committed, retrying the exact same cached action_key is refused.
    allow_any_instance_of(Timekeeping::PhoneClock).to receive(:replay_or_conflict!).and_call_original
    TenantScope.with_company(company.id) do
      expect do
        service_for_worker.clock_in!(action_key: "ck-race-revoked-replay")
      end.to raise_error(Timekeeping::PhoneClock::AuthorizationError)
    end
  ensure
    worker_release << true if replay_thread&.alive?
    join_fixture_threads(replay_thread, revoker_thread)
  end

  it "locks Organization before Company so concurrent DemoStop serializes without deadlocking" do
    worker_holding = Queue.new
    worker_release = Queue.new
    stop_ready = Queue.new

    allow(TimekeepingShift).to receive(:create!).and_wrap_original do |original, *args, **kwargs|
      record = original.call(*args, **kwargs)
      worker_holding << true
      Timeout.timeout(safety_timeout) { worker_release.pop }
      record
    end

    clock_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        TenantScope.with_company(company.id) do
          service_for_worker.clock_in!(action_key: "ck-race-demo-stop")
        end
      end
    rescue StandardError => error
      worker_holding << error
      raise
    end

    signal = Timeout.timeout(safety_timeout) { worker_holding.pop }
    raise signal if signal.is_a?(Exception)

    stopper_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        stop_ready << conn.select_value("SELECT pg_backend_pid()")
        TenantScope.as_system(reason: "Concurrent emergency demo stop during phone clock write") do
          EmployeeAppSwitch::DemoStop.call(
            organization: Organization.find(organization.id),
            actor: User.find(admin.id),
            reason: "Emergency stop during phone clock write"
          )
        end
      end
    end

    stop_pid = Timeout.timeout(safety_timeout) { stop_ready.pop }
    # DemoStop waits on the Organization lock already held by PhoneClock.
    expect(wait_for_lock_wait(stop_pid)).to be(true)

    worker_release << true
    expect(clock_thread.value.status_code).to eq(201)
    expect { stopper_thread.value }.not_to raise_error

    # After DemoStop commits, both new punches and cached retries are refused.
    TenantScope.with_company(company.id) do
      expect do
        service_for_worker.clock_in!(action_key: "ck-race-demo-stop")
      end.to raise_error(Timekeeping::PhoneClock::AuthorizationError)
    end
  ensure
    worker_release << true if clock_thread&.alive?
    join_fixture_threads(clock_thread, stopper_thread)
  end

  it "serializes EmployeeStatusTransitionService#terminate! with phone clock writes without deadlocking" do
    outcomes = run_parallel do |index|
      if index == 0
        begin
          [ :clock_in, service_for_worker.clock_in!(action_key: "ck-race-terminate") ]
        rescue Timekeeping::PhoneClock::AuthorizationError
          [ :clock_in_refused, nil ]
        end
      else
        EmployeeStatusTransitionService.new(
          employee: Employee.find(employee.id),
          actor: User.find(admin.id)
        ).terminate!(effective_date: PayrollBusinessClock.today.iso8601)
        [ :terminated, nil ]
      end
    end

    expect(outcomes.map(&:first)).to include(:terminated)
    clock_outcome = outcomes.find { |kind, _| kind != :terminated }
    expect(%i[clock_in clock_in_refused]).to include(clock_outcome.first)

    TenantScope.with_company(company.id) do
      expect do
        service_for_worker.clock_in!(action_key: "ck-race-terminate")
      end.to raise_error(Timekeeping::PhoneClock::AuthorizationError)
    end
  end

  it "serializes EmployeeAppSwitch::Update master-switch-off with phone clock locks and bypasses SQL and CompanyFeatures caches for new writes and replays" do
    # Record a saved clock-in first so we can verify both new action and stored replay are denied.
    TenantScope.with_company(company.id) do
      first = service_for_worker.clock_in!(action_key: "ck-master-replay")
      expect(first.status_code).to eq(201)
      out = service_for_worker.clock_out!(action_key: "ck-master-out")
      expect(out.status_code).to eq(200)
    end

    # Interleaving: EmployeeAppSwitch::Update holds Company FOR UPDATE while turning off master switch.
    # PhoneClock waits on Company (same Organization -> Company lock order)
    # even when the caller thread already warmed Rails SQL query cache and CompanyFeatures cache.
    switch_holding = Queue.new
    switch_release = Queue.new
    worker_ready = Queue.new

    allow(EmployeeAppSwitch::ProfileWriter).to receive(:apply!).and_wrap_original do |original, *args, **kwargs|
      result = original.call(*args, **kwargs)
      switch_holding << true
      Timeout.timeout(safety_timeout) { switch_release.pop }
      result
    end

    switch_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        TenantScope.with_company(company.id) do
          EmployeeAppSwitch::Update.new(
            company: Company.find(company.id),
            actor: User.find(admin.id),
            changes: { EmployeeAppSwitch::MASTER => false },
            reason: "Concurrent master switch off",
            session_claims: nil
          ).call
        end
      end
    rescue StandardError => error
      switch_holding << error
      raise
    end

    signal = Timeout.timeout(safety_timeout) { switch_holding.pop }
    raise signal if signal.is_a?(Exception)

    # Start worker with primed SQL query cache and CompanyFeatures cache (simulating earlier controller reads).
    worker_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        TenantScope.with_company(company.id) do
          ActiveRecord::Base.cache do
            CompanyFeatures.with_cache do
              warmed_link = EmployeeAccountLink.find(link.id)
              warmed_user = User.find(worker.id)
              # Warm both SQL query cache and CompanyFeatures cache before EmployeeAppSwitch commits.
              expect(CompanyFeatures.for(warmed_link.company, retire_windows: false).employee_portal_enabled?).to be(true)
              expect(Timekeeping::PhoneClock.can_clock?(link: warmed_link, user: warmed_user)).to be(true)

              worker_ready << conn.select_value("SELECT pg_backend_pid()")
              Timekeeping::PhoneClock.new(context: warmed_link, actor: warmed_user, link: warmed_link)
                .clock_in!(action_key: "ck-master-new-after-off")
            end
          end
        end
      end
    end

    worker_pid = Timeout.timeout(safety_timeout) { worker_ready.pop }
    expect(wait_for_lock_wait(worker_pid)).to be(true)

    switch_release << true
    expect { switch_thread.value }.not_to raise_error
    expect { worker_thread.value }.to raise_error(Timekeeping::PhoneClock::AuthorizationError)

    # Also verify a stored replay is denied even when outer SQL and CompanyFeatures caches were primed beforehand.
    TenantScope.with_company(company.id) do
      expect(TimekeepingShift.where(company_id: company.id).count).to eq(1)
      expect(TimekeepingPunch.where(company_id: company.id).count).to eq(2)

      ActiveRecord::Base.cache do
        CompanyFeatures.with_cache do
          stale_company = Company.find(company.id)
          # Inject a stale positive CompanyFeatures cache entry to prove without_cache bypasses it.
          Current.company_features_cache[[ stale_company.id, PayrollBusinessClock.today, false ]] =
            instance_double(CompanyFeatures, employee_portal_enabled?: true, subdomain_enabled?: true)

          expect do
            service_for_worker.clock_in!(action_key: "ck-master-replay")
          end.to raise_error(Timekeeping::PhoneClock::AuthorizationError)
        end
      end
    end
  ensure
    switch_release << true if switch_thread&.alive?
    join_fixture_threads(switch_thread, worker_thread)
  end

  it "checks locked Organization and Company active status uncached and denies new writes and replays when deactivated" do
    TenantScope.with_company(company.id) do
      first = service_for_worker.clock_in!(action_key: "ck-org-replay")
      expect(first.status_code).to eq(201)
      expect(service_for_worker.clock_out!(action_key: "ck-org-out").status_code).to eq(200)
    end

    TenantScope.with_company(company.id) do
      ActiveRecord::Base.cache do
        warmed_link = EmployeeAccountLink.find(link.id)
        warmed_user = User.find(worker.id)
        # Prime query cache with active company and organization.
        expect(warmed_link.company.active?).to be(true)
        expect(warmed_link.company.organization.active?).to be(true)

        # Deactivate company in a separate connection so this thread's query cache is stale.
        Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            Company.where(id: company.id).update_all(active: false)
          end
        end.join

        expect do
          Timekeeping::PhoneClock.new(context: warmed_link, actor: warmed_user, link: warmed_link)
            .clock_in!(action_key: "ck-company-inactive-new")
        end.to raise_error(Timekeeping::PhoneClock::AuthorizationError)

        expect do
          Timekeeping::PhoneClock.new(context: warmed_link, actor: warmed_user, link: warmed_link)
            .clock_in!(action_key: "ck-org-replay")
        end.to raise_error(Timekeeping::PhoneClock::AuthorizationError)
      end

      # Restore company active and deactivate organization instead.
      Company.where(id: company.id).update_all(active: true)
      ActiveRecord::Base.cache do
        warmed_link = EmployeeAccountLink.find(link.id)
        warmed_user = User.find(worker.id)
        expect(warmed_link.company.organization.active?).to be(true)

        Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            Organization.where(id: organization.id).update_all(status: "inactive")
          end
        end.join

        expect do
          Timekeeping::PhoneClock.new(context: warmed_link, actor: warmed_user, link: warmed_link)
            .clock_in!(action_key: "ck-org-inactive-new")
        end.to raise_error(Timekeeping::PhoneClock::AuthorizationError)

        expect do
          Timekeeping::PhoneClock.new(context: warmed_link, actor: warmed_user, link: warmed_link)
            .clock_in!(action_key: "ck-org-replay")
        end.to raise_error(Timekeeping::PhoneClock::AuthorizationError)
      end

      expect(TimekeepingShift.where(company_id: company.id).count).to eq(1)
      expect(TimekeepingPunch.where(company_id: company.id).count).to eq(2)
    end
  end

  { organization: { status: "inactive" }, company: { active: false } }.each do |parent, fields|
    it "holds the #{parent} status gate until the clock transaction commits" do
      clock_holding = Queue.new
      clock_release = Queue.new
      update_ready = Queue.new
      start_update = Queue.new

      update = clock_thread_in_company(update_ready, go: start_update) { public_send(parent).reload.update!(fields) }
      update_pid = Timeout.timeout(safety_timeout) { update_ready.pop }
      clock = clock_thread_in_company do
        TimekeepingShift.transaction do
          result = service_for_worker.clock_in!(action_key: "parent-gate")
          clock_holding << result.status_code
          Timeout.timeout(safety_timeout) { clock_release.pop }
        end
      end
      expect(Timeout.timeout(safety_timeout) { clock_holding.pop }).to eq(201)

      start_update << true
      expect(wait_for_lock_wait(update_pid)).to be(true)
      clock_release << true
      expect(Timeout.timeout(safety_timeout) { update.value }).to be(true)
    ensure
      start_update << true
      clock_release << true
      join_fixture_threads(clock, update)
    end

    it "rechecks #{parent} status after a pending update commits before either a new action or replay" do
      TenantScope.with_company(company.id) do
        expect(service_for_worker.clock_in!(action_key: "parent-replay").status_code).to eq(201)
        expect(service_for_worker.clock_out!(action_key: "parent-out").status_code).to eq(200)
      end
      status_holding = Queue.new
      status_release = Queue.new
      clocks_ready = Queue.new
      start_clocks = Queue.new
      clocks = %w[parent-new parent-replay].map do |key|
        clock_thread_in_company(clocks_ready, go: start_clocks) do
          service_for_worker.clock_in!(action_key: key)
        rescue Timekeeping::PhoneClock::AuthorizationError => error
          error.code
        end
      end
      clock_pids = 2.times.map { Timeout.timeout(safety_timeout) { clocks_ready.pop } }

      update = clock_thread_in_company do
        public_send(parent).class.transaction do
          public_send(parent).reload.update!(fields)
          status_holding << true
          Timeout.timeout(safety_timeout) { status_release.pop }
        end
      end
      Timeout.timeout(safety_timeout) { status_holding.pop }

      2.times { start_clocks << true }
      clock_pids.each { |pid| expect(wait_for_lock_wait(pid)).to be(true) }
      status_release << true
      expect(Timeout.timeout(safety_timeout) { clocks.map(&:value) }).to eq(%w[clock_unavailable clock_unavailable])
      TenantScope.with_company(company.id) do
        expect(TimekeepingClockAction.where(company_id: company.id).order(:id).pluck(:action_key)).to eq(%w[parent-replay parent-out])
      end
    ensure
      2.times { start_clocks << true } if start_clocks
      status_release << true if status_release
      join_fixture_threads(update, *clocks)
    end
  end

  it "checks Guam termination again after a subject lock wait for a new action and a saved replay" do
    midnight = Time.current.in_time_zone("Pacific/Guam").change(hour: 0) + 1.day
    travel_to(midnight - 1.second)
    TenantScope.with_company(company.id) do
      employee.update!(termination_date: midnight.to_date)
      saved = service_for_worker.clock_in!(action_key: "before-termination")
      expect(saved.payload.dig("punch", "work_date")).to eq((midnight.to_date - 1).iso8601)
      expect(service_for_worker.clock_in!(action_key: "before-termination").replayed).to be(true)
      expect(service_for_worker.clock_out!(action_key: "out-before-termination").status_code).to eq(200)
    end

    holding = Queue.new
    release = Queue.new
    ready = Queue.new
    start_clocks = Queue.new
    clocks = %w[at-termination before-termination].map do |key|
      clock_thread_in_company(ready, go: start_clocks) do
        service_for_worker.clock_in!(action_key: key)
      rescue Timekeeping::PhoneClock::AuthorizationError => error
        error.code
      end
    end
    clock_pids = 2.times.map { Timeout.timeout(safety_timeout) { ready.pop } }

    locker = clock_thread_in_company do
      TimekeepingClockSubject.transaction do
        TimekeepingClockSubject.where(company_id: company.id, employee_id: employee.id).lock.sole
        holding << true
        Timeout.timeout(safety_timeout) { release.pop }
      end
    end
    Timeout.timeout(safety_timeout) { holding.pop }

    2.times { start_clocks << true }
    clock_pids.each { |pid| expect(wait_for_lock_wait(pid)).to be(true) }
    travel_to(midnight)
    release << true
    expect(Timeout.timeout(safety_timeout) { clocks.map(&:value) }).to eq(%w[clock_unavailable clock_unavailable])

    TenantScope.with_company(company.id) do
      expect(TimekeepingPunch.where(company_id: company.id).count).to eq(2)
      expect(TimekeepingClockAction.where(company_id: company.id).order(:id).pluck(:action_key))
        .to eq(%w[before-termination out-before-termination])
    end
  ensure
    2.times { start_clocks << true } if start_clocks
    release << true if release
    join_fixture_threads(locker, *clocks)
    travel_back
  end

  it "refuses clock-out when the shift lock wait crosses the Guam termination boundary" do
    midnight = Time.current.in_time_zone("Pacific/Guam").change(hour: 0) + 1.day
    travel_to(midnight - 1.second)
    TenantScope.with_company(company.id) do
      employee.update!(termination_date: midnight.to_date)
      expect(service_for_worker.clock_in!(action_key: "in-before-termination").status_code).to eq(201)
    end

    holding = Queue.new
    release = Queue.new
    ready = Queue.new
    start_clock = Queue.new
    clock = clock_thread_in_company(ready, go: start_clock) do
      service_for_worker.clock_out!(action_key: "out-after-termination")
    rescue Timekeeping::PhoneClock::AuthorizationError => error
      error.code
    end
    clock_pid = Timeout.timeout(safety_timeout) { ready.pop }

    locker = clock_thread_in_company do
      TimekeepingShift.transaction do
        TimekeepingShift.where(company_id: company.id).lock.sole
        holding << true
        Timeout.timeout(safety_timeout) { release.pop }
      end
    end
    Timeout.timeout(safety_timeout) { holding.pop }

    start_clock << true
    expect(wait_for_lock_wait(clock_pid)).to be(true)
    travel_to(midnight)
    release << true
    expect(Timeout.timeout(safety_timeout) { clock.value }).to eq("clock_unavailable")

    TenantScope.with_company(company.id) do
      expect(TimekeepingShift.where(company_id: company.id).sole).to be_working
      expect(TimekeepingPunch.where(company_id: company.id).sole.punch_type).to eq("clock_in")
      expect(TimekeepingClockAction.where(company_id: company.id).sole.action_key).to eq("in-before-termination")
    end
  ensure
    start_clock << true if start_clock
    release << true if release
    join_fixture_threads(locker, clock)
    travel_back
  end

  it "reads active shift, recent history and punches from one snapshot across a committed clock-out" do
    TenantScope.with_company(company.id) do
      expect(service_for_worker.clock_in!(action_key: "read-before-out").status_code).to eq(201)
    end
    read_started = Queue.new
    read_release = Queue.new
    reader = clock_thread_in_company do
      reader_thread = Thread.current
      paused = false
      listener = lambda do |_name, _start, _finish, _id, payload|
        if Thread.current == reader_thread && !paused && payload[:sql].include?('FROM "timekeeping_shifts"')
          paused = true
          read_started << true
          Timeout.timeout(safety_timeout) { read_release.pop }
        end
      end
      ActiveSupport::Notifications.subscribed(listener, "sql.active_record") { service_for_worker.status_payload }
    end
    Timeout.timeout(safety_timeout) { read_started.pop }
    TenantScope.with_company(company.id) do
      expect(service_for_worker.clock_out!(action_key: "out-during-read").status_code).to eq(200)
    end
    read_release << true

    before = Timeout.timeout(safety_timeout) { reader.value }
    expect(before.fetch("status")).to eq("working")
    expect(before.fetch("recent_shifts")).to eq([ before.fetch("active_shift") ])
    expect(before.dig("active_shift", "punches").pluck("punch_type")).to eq([ "clock_in" ])
    TenantScope.with_company(company.id) do
      after = service_for_worker.status_payload
      expect(after.fetch("status")).to eq("clocked_out")
      expect(after.fetch("active_shift")).to be_nil
      expect(after.dig("recent_shifts", 0, "punches").pluck("punch_type")).to eq(%w[clock_in clock_out])
    end
  ensure
    read_release << true if read_release
    join_fixture_threads(reader)
  end

  # The signed-in request fixtures do not need terms, and this group commits its data.
  context "with a real assisted W-4 handoff under enforced RLS", employee_terms_fixture: false do
    include EmployeeLinkHelpers
    include EnforcedRlsHelpers
    include W4ReviewSpecHelpers

    let(:admin) { create(:user, role: :super_admin, company: company, organization: organization, clerk_id: "tk_admin_#{token}") }
    let(:worker) do
      create(:user, :with_client_assignment, role: :client, client_access_level: :manager,
        company: company, organization: organization, email: worker_email, clerk_id: "tk_worker_#{token}")
    end
    let(:other_company) do
      create(:company, organization: organization, demo: true, subdomain_slug: "tk-w4-demo-#{token}")
    end
    let(:w4_company) { other_company }
    let(:recipient) { create(:employee, company: w4_company, department: nil) }
    let(:sid) { "sess_shared_#{token}" }
    def connection
      ActiveRecord::Base.connection
    end

    # The handoff launches on the 2026 Form W-4 edition, and Payroll has no final
    # 2027 edition, so the whole example (fixtures included) stays in 2026
    # Guam time instead of failing once the calendar reaches January.
    around do |example|
      previous = ENV[AssistedW4ProxyIp::SECRET_ENV]
      ENV[AssistedW4ProxyIp::SECRET_ENV] = "synthetic-assist-proxy"
      travel_to(Time.find_zone("Pacific/Guam").local(2026, 6, 20, 10)) { example.run }
    ensure
      ENV[AssistedW4ProxyIp::SECRET_ENV] = previous
    end

    before do
      create(:company_assignment, user: worker, company: other_company)
      expect(worker.reload.accessible_company_ids).to contain_exactly(company.id, other_company.id)
      TenantScope.with_company(w4_company.id) do
        recipient
        if w4_company != company
          w4_company.client_operating_profiles.create!(effective_on: PayrollBusinessClock.today, version: 1,
            offering: "payroll_service", hours_source: "manual")
        end
        enable_w4_review!(w4_company, admin)
        ModuleSwitch.turn_on!(w4_company, W4AssistedSigning::SWITCH_KEY, actor: admin, expected_id: nil,
          session_claims: { "sub" => admin.clerk_id, "iat" => Time.current.to_i, "fva" => [ 0, 1 ], "two_factor_enabled" => true })
      end
      expect(EmployeeAppSwitch::Enforcement.database_state).to include(phase: "enforced")
    end

    after do
      TenantScope.as_system(reason: "Remove the committed assisted signing concurrency fixtures") do
        connection.transaction do
          company_ids = [ company.id, other_company.id ]
          connection.execute("ALTER TABLE employee_w4_assisted_sessions DISABLE TRIGGER employee_w4_assisted_sessions_lifecycle")
          EmployeeW4AssistedSession.where(company_id: company_ids).delete_all
          connection.execute("ALTER TABLE employee_w4_assisted_sessions ENABLE TRIGGER employee_w4_assisted_sessions_lifecycle")
          connection.execute("ALTER TABLE company_module_switches DISABLE TRIGGER company_module_switches_close_once")
          CompanyModuleSwitch.where(company_id: other_company.id).delete_all
          connection.execute("ALTER TABLE company_module_switches ENABLE TRIGGER company_module_switches_close_once")
          connection.execute("ALTER TABLE w4_ceremony_versions DISABLE TRIGGER w4_ceremony_versions_append_only")
          W4CeremonyVersion.where(company_id: company_ids).delete_all
          connection.execute("ALTER TABLE w4_ceremony_versions ENABLE TRIGGER w4_ceremony_versions_append_only")
          with_audit_log_owner_escape_hatch { AuditLog.where(company_id: other_company.id).delete_all }
          CompanyAssignment.where(user_id: worker.id).delete_all
          ClientOperatingProfile.where(company_id: other_company.id).delete_all
          EmployeeCompensationChange.where(company_id: other_company.id).delete_all
          Employee.where(company_id: other_company.id).delete_all
          Company.where(id: other_company.id).delete_all

          @original_rls_tables&.each do |row|
            table = connection.quote_table_name(row.fetch("table"))
            connection.execute("ALTER TABLE #{table} NO FORCE ROW LEVEL SECURITY") unless row.fetch("forced")
            connection.execute("ALTER TABLE #{table} DISABLE ROW LEVEL SECURITY") unless row.fetch("enabled")
          end
        end
      end
    ensure
      remove_committed_clock_role!
      EmployeeAppSwitch::Enforcement.reset_cache!
    end

    def prepare_demo_enforcement!
      @original_rls_tables = RlsDatabase.table_status(connection)
      # PostgreSQL roles span databases. This group commits setup and therefore
      # needs a unique role that cannot affect another CI shard's payroll_app.
      role = "phone_clock_spec_#{SecureRandom.hex(12)}"
      connection.transaction { enforce_as_runtime_role!(role: role) }
      @committed_clock_role = role
    end

    def remove_committed_clock_role!
      return unless @committed_clock_role

      role = connection.quote_column_name(@committed_clock_role)
      connection.transaction do
        connection.execute("DROP OWNED BY #{role} RESTRICT")
        connection.execute("DROP ROLE #{role}")
      end
    end

    # A real request uses the restricted role for every query, with no outer
    # transaction, so Phase A commits before the injected Clerk call starts.
    def runtime_request
      ActiveRecord::Base.connection_pool.with_connection do |db|
        db.execute("SET ROLE #{db.quote_column_name(@committed_clock_role)}")
        session = ActionDispatch::Integration::Session.new(Rails.application)
        session.https!
        yield session, db
        session.response
      ensure
        db.execute("RESET ROLE")
      end
    end

    def launch_handoff(session_id = sid)
      response = runtime_request do |http|
        http.post "/api/v1/client/employees/#{recipient.id}/w4_assisted_sessions", as: :json,
          params: { assisted_id_type: "guam_driver_license", form_year: 2026, attestation_confirmed: true },
          headers: bearer(worker.clerk_id, sid: session_id, fva: [ 0, 1 ], two_factor_enabled: true)
            .merge("X-Company-Id" => w4_company.id.to_s)
      end
      expect(response).to have_http_status(:created), response.body
      {
        "X-Assisted-W4-Grant" => response.parsed_body.dig("data", "launch_grant"),
        "Cookie" => response.headers.fetch("Set-Cookie").split(";", 2).first
      }
    end

    # With go:, the redemption holds its own connection and reports its backend
    # pid before it starts, so connection checkout never counts against a
    # window in which another thread holds a lock.
    def redeem_handoff(headers, ready: nil, go: nil)
      runtime_request do |http, db|
        ready << db.select_value("SELECT pg_backend_pid()") if ready
        Timeout.timeout(safety_timeout) { go.pop } if go
        http.post "/api/v1/assisted_w4/sessions/redeem", headers: headers, as: :json
      end
    end

    def phone_request(key, session_id: sid, action: "in", worker_link: link, &observer)
      origin = TenantSubdomainRegistry.tenant_origin(company.subdomain_slug)
      headers = bearer(worker_link.user.clerk_id, sid: session_id, azp: origin, fva: [ 0, 1 ], two_factor_enabled: true)
        .merge("Origin" => origin, "X-Employee-Link-Id" => worker_link.id.to_s)
      runtime_request do |http|
        run = -> { http.post "/api/v1/employee/clock/#{action}", params: { action_key: key }, headers: headers, as: :json }
        if observer
          request_thread = Thread.current
          listener = ->(_name, _start, _finish, _id, payload) { observer.call(payload[:sql]) if Thread.current == request_thread }
          ActiveSupport::Notifications.subscribed(listener, "sql.active_record", &run)
        else
          run.call
        end
      end
    end

    { "a new write" => "after-handoff", "a saved replay" => "before-handoff" }.each do |description, key|
      it "denies #{description} after global auth when the other company commits Phase A" do
        grant = launch_handoff
        unrelated_link = TenantScope.with_company(company.id) do
          unrelated_employee = create(:employee, company: company, department: nil)
          EmployeeAccountLink.create!(company: company, employee: unrelated_employee, user: admin, status: "active")
        end
        saved = phone_request("before-handoff")
        expect(saved).to have_http_status(:created), saved.body
        expect(phone_request("before-handoff").headers["X-Idempotent-Replay"]).to eq("true")
        expect(phone_request("out-before-handoff", action: "out")).to have_http_status(:ok)

        auth_passed = Queue.new
        resume_clock = Queue.new
        clerk_called = Queue.new
        resume_clerk = Queue.new
        allow(clerk).to receive(:revoke_and_confirm_session).with(sid, expected_user_id: worker.clerk_id) do
          clerk_called << ActiveRecord::Base.connection.open_transactions
          Timeout.timeout(safety_timeout) { resume_clerk.pop }
          { confirmed: true, status: "revoked" }
        end

        clock = Thread.new do
          paused = false
          phone_request(key) do |sql|
            if !paused && TenantScope.current&.mode == "system" && sql.include?('FROM "employee_w4_assisted_sessions"')
              paused = true
              auth_passed << true
              Timeout.timeout(safety_timeout) { resume_clock.pop }
            end
          end
        end
        Timeout.timeout(safety_timeout) { auth_passed.pop }

        redemption = Thread.new { redeem_handoff(grant) }
        expect(Timeout.timeout(safety_timeout) { clerk_called.pop }).to eq(0)
        TenantScope.with_company(other_company.id) do
          expect(EmployeeW4AssistedSession.where(company_id: other_company.id).sole.redemption_attempted_at).to be_present
        end
        runtime_request do |_http, db|
          expect(db.select_value("SELECT current_user")).to eq(@committed_clock_role)
          TenantScope.with_company(company.id) do
            expect(EmployeeW4AssistedSession.where(company_id: other_company.id).exists?).to be(false)
          end
        end
        expect(redeem_handoff(grant)).to have_http_status(:gone)
        resume_clock << true
        response = Timeout.timeout(safety_timeout) { clock.value }
        expect(response).to have_http_status(:unauthorized), response.body
        expect(response.parsed_body).to eq(EmployeeLinks::SessionFence::SIGN_IN_AGAIN.stringify_keys)
        expect(response.headers["X-Idempotent-Replay"]).to be_nil
        expect(phone_request("fresh-session", session_id: "sess_fresh")).to have_http_status(:created)
        expect(phone_request("before-handoff", session_id: "sess_fresh").parsed_body).to eq(saved.parsed_body)
        unrelated_clock = phone_request("unrelated-worker", session_id: "sess_unrelated", worker_link: unrelated_link)
        expect(unrelated_clock).to have_http_status(:created), unrelated_clock.body
        expect(phone_request("still-fenced")).to have_http_status(:unauthorized)
        TenantScope.with_company(company.id) do
          expect(TimekeepingClockAction.where(company_id: company.id).order(:id).pluck(:action_key))
            .to eq(%w[before-handoff out-before-handoff fresh-session unrelated-worker])
        end

        resume_clerk << true
        expect(Timeout.timeout(safety_timeout) { redemption.value }).to have_http_status(:ok)
        expect(redeem_handoff(grant)).to have_http_status(:gone)
        expect(clerk).to have_received(:revoke_and_confirm_session).once
      ensure
        resume_clock << true if resume_clock
        resume_clerk << true if resume_clerk
        join_fixture_threads(clock, redemption)
      end
    end

    it "lets a clock already holding the User lock commit before redemption in another company" do
      grant = launch_handoff
      clock_holding = Queue.new
      release_clock = Queue.new
      redeem_ready = Queue.new
      start_redemption = Queue.new
      allow(clerk).to receive(:revoke_and_confirm_session).with(sid, expected_user_id: worker.clerk_id)
        .and_return(confirmed: true, status: "revoked")

      # The redemption checks out its connection before the clock takes the
      # User lock. A slow checkout (a busy CI pool, a reaper pass, a new
      # backend) then can't eat into the clock's hold.
      redemption = Thread.new { redeem_handoff(grant, ready: redeem_ready, go: start_redemption) }
      redemption_pid = Timeout.timeout(safety_timeout) { redeem_ready.pop }
      clock = Thread.new do
        phone_request("committed-first") do |sql|
          if sql.include?('FROM "timekeeping_clock_actions"')
            clock_holding << true
            Timeout.timeout(safety_timeout) { release_clock.pop }
          end
        end
      end
      Timeout.timeout(safety_timeout) { clock_holding.pop }
      start_redemption << true
      expect(wait_for_lock_wait(redemption_pid)).to be(true)
      expect(clerk).not_to have_received(:revoke_and_confirm_session)
      release_clock << true

      expect(Timeout.timeout(safety_timeout) { clock.value }).to have_http_status(:created)
      expect(Timeout.timeout(safety_timeout) { redemption.value }).to have_http_status(:ok)
      expect(phone_request("committed-first")).to have_http_status(:unauthorized)
      expect(phone_request("committed-first", session_id: "fresh-replay").headers["X-Idempotent-Replay"]).to eq("true")
    ensure
      start_redemption << true if start_redemption
      release_clock << true if release_clock
      join_fixture_threads(clock, redemption)
    end

    context "for a failed redemption in the clock's own company" do
      let(:w4_company) { company }

      it "keeps the handoff one-use and denies its SID while unrelated sessions can still clock" do
        grant = launch_handoff
        allow(clerk).to receive(:revoke_and_confirm_session).with(sid, expected_user_id: worker.clerk_id)
          .and_return(confirmed: false, error: "synthetic provider failure")
        expect(redeem_handoff(grant)).to have_http_status(:forbidden)
        expect(redeem_handoff(grant)).to have_http_status(:gone)
        expect(clerk).to have_received(:revoke_and_confirm_session).once
        expect(phone_request("fenced-after-failure")).to have_http_status(:unauthorized)
        expect(phone_request("different-sid-after-failure", session_id: "fresh-after-failure")).to have_http_status(:created)
        expect(launch_handoff("sess_fresh_after_failure").fetch("X-Assisted-W4-Grant")).to be_present
      end
    end
  end
end
