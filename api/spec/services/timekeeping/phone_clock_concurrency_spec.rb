# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe "Timekeeping phone clock concurrency and lock order", :postgres_concurrency do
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
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    TenantScope.with_company(company.id) do
      company.client_operating_profiles.create!(
        effective_on: PayrollBusinessClock.today,
        version: 1,
        offering: "payroll_service",
        hours_source: "manual",
        employee_portal_enabled: true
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

  after do
    TenantScope.as_system(reason: "Remove only this concurrency spec's committed fixtures") do
      connection = ActiveRecord::Base.connection
      connection.transaction do
        triggers = [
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

        AuditLog.where(organization_id: organization.id).delete_all
        EmployeeAppClerkRevocation.where(organization_id: organization.id).delete_all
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

  def wait_for_lock_wait(pid)
    100.times do
      blocked = ActiveRecord::Base.connection.select_value(
        ActiveRecord::Base.sanitize_sql_array([
          "SELECT wait_event_type = 'Lock' FROM pg_stat_activity WHERE pid = ?", pid
        ])
      )
      return true if blocked

      sleep 0.02
    end
    false
  end

  def run_parallel(&block)
    barrier = Queue.new
    go = Queue.new
    threads = 2.times.map do |index|
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          barrier << index
          Timeout.timeout(10) { go.pop }
          TenantScope.with_company(company.id) { block.call(index) }
        end
      end
    end

    2.times { Timeout.timeout(10) { barrier.pop } }
    2.times { go << true }
    Timeout.timeout(15) { threads.map(&:value) }
  ensure
    2.times { go << true }
    threads&.each { |thread| Timeout.timeout(15) { thread.join } }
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
      Timeout.timeout(10) { revoke_release.pop }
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

    signal = Timeout.timeout(10) { revoke_holding.pop }
    raise signal if signal.is_a?(Exception)

    worker_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        worker_ready << conn.select_value("SELECT pg_backend_pid()")
        TenantScope.with_company(company.id) do
          service_for_worker.clock_in!(action_key: "ck-race-revoked-new")
        end
      end
    end

    worker_pid = Timeout.timeout(10) { worker_ready.pop }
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
      Timeout.timeout(10) { worker_release.pop }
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

    signal = Timeout.timeout(10) { worker_holding.pop }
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

    revoker_pid = Timeout.timeout(10) { revoker_ready.pop }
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
  end

  it "locks Organization before Company so concurrent DemoStop serializes without deadlocking" do
    worker_holding = Queue.new
    worker_release = Queue.new
    stop_ready = Queue.new

    allow(TimekeepingShift).to receive(:create!).and_wrap_original do |original, *args, **kwargs|
      record = original.call(*args, **kwargs)
      worker_holding << true
      Timeout.timeout(10) { worker_release.pop }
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

    signal = Timeout.timeout(10) { worker_holding.pop }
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

    stop_pid = Timeout.timeout(10) { stop_ready.pop }
    # DemoStop waits on the Organization lock already held FOR KEY SHARE by PhoneClock (no Org<->Company deadlock).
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
    # PhoneClock waits on Company FOR KEY SHARE (same Organization -> Company lock order, zero deadlock)
    # even when the caller thread already warmed Rails SQL query cache and CompanyFeatures cache.
    switch_holding = Queue.new
    switch_release = Queue.new
    worker_ready = Queue.new

    allow(EmployeeAppSwitch::ProfileWriter).to receive(:apply!).and_wrap_original do |original, *args, **kwargs|
      result = original.call(*args, **kwargs)
      switch_holding << true
      Timeout.timeout(10) { switch_release.pop }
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

    signal = Timeout.timeout(10) { switch_holding.pop }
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

    worker_pid = Timeout.timeout(10) { worker_ready.pop }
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
end
