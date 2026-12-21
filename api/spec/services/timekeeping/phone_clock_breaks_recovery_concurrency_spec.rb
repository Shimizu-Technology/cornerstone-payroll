# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe "Timekeeping breaks and recovery concurrency", :postgres_concurrency do
  self.use_transactional_tests = false

  let!(:token) { SecureRandom.hex(4) }
  let!(:organization) { create(:organization, slug: "tk-br-conc-org-#{token}", client_limit: 5) }
  let!(:company) do
    create(:company,
      organization: organization,
      name: "Clock Breaks Concurrency Demo #{token}",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "tk-br-conc-#{token}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "tk-br-conc-#{token}" })
  end
  let!(:admin) { create(:user, role: :org_admin, company: company, organization: organization, email: "tk-br-admin-#{token}@example.test", clerk_id: "tk_br_admin_#{token}") }
  let!(:employee) { create(:employee, company: company, department: nil, hire_date: Date.new(2026, 1, 1)) }
  let!(:worker_email) { "tk-br-worker-#{token}@demo-clock.example" }
  let!(:worker) { create(:user, role: :portal_employee, company: company, organization: organization, name: "Ana Cruz", email: worker_email, clerk_id: "tk_br_worker_#{token}") }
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

  after do
    TenantScope.as_system(reason: "Remove only this concurrency spec's committed fixtures") do
      connection = ActiveRecord::Base.connection
      connection.transaction do
        triggers = [
          [ "timekeeping_shift_attendances", "timekeeping_shift_attendances_append_only" ],
          [ "timekeeping_recovery_events", "timekeeping_recovery_events_append_only" ],
          [ "timekeeping_shift_exceptions", "timekeeping_shift_exceptions_append_only" ],
          [ "timekeeping_breaks", "timekeeping_breaks_lifecycle" ],
          [ "timekeeping_clock_actions", "timekeeping_clock_actions_append_only" ],
          [ "timekeeping_punches", "timekeeping_punches_append_only" ],
          [ "timekeeping_shifts", "timekeeping_shifts_lifecycle" ],
          [ "timekeeping_clock_subjects", "timekeeping_clock_subjects_lifecycle" ],
          [ "employee_app_activations", "employee_app_activations_immutable" ],
          [ "company_module_switches", "company_module_switches_close_once" ]
        ]
        triggers.each { |table, trigger| connection.execute("ALTER TABLE #{table} DISABLE TRIGGER #{trigger}") }
        with_audit_log_owner_escape_hatch { AuditLog.where(organization_id: organization.id).delete_all }
        TimekeepingShiftAttendance.where(company_id: company.id).delete_all
        TimekeepingRecoveryEvent.where(company_id: company.id).delete_all
        TimekeepingShiftException.where(company_id: company.id).delete_all
        TimekeepingBreak.where(company_id: company.id).delete_all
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
        triggers.each { |table, trigger| connection.execute("ALTER TABLE #{table} ENABLE TRIGGER #{trigger}") }
        User.where(id: [ admin.id, worker.id ]).delete_all
        Company.where(id: company.id).delete_all
        Organization.where(id: organization.id).delete_all
      end
    end
  end

  def run_parallel(&block_a)
    barrier = Queue.new
    go = Queue.new
    threads = %i[a b].map do |side|
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          barrier << side
          Timeout.timeout(10) { go.pop }
          TenantScope.with_company(company.id) { block_a.call(side) }
        end
      end
    end

    2.times { Timeout.timeout(10) { barrier.pop } }
    2.times { go << :go }
    Timeout.timeout(15) { threads.map(&:value) }
  ensure
    2.times { go << :go }
    join_errors = []
    threads&.each_with_index do |thread, idx|
      begin
        unless thread.join(15)
          thread.kill
          thread.join(5)
        end
      rescue StandardError => error
        join_errors << "worker[#{idx}]: #{error.class}: #{error.message}"[0, 200]
      end
    end
    warn("run_parallel teardown diagnostics: #{join_errors.join(' | ')}") if join_errors.any?
  end

  def build_clock
    fresh_link = EmployeeAccountLink.find(link.id)
    fresh_user = User.find(worker.id)
    Timekeeping::PhoneClock.new(context: fresh_link, actor: fresh_user, link: fresh_link)
  end

  it "preserves one break when concurrent break_start requests race with distinct keys" do
    shift_id = TenantScope.with_company(company.id) do
      build_clock.clock_in!(action_key: "conc-in-#{token}").payload.dig("shift", "id")
    end

    results = run_parallel do |side|
      build_clock.start_break!(action_key: "conc-brk-#{side}-#{token}", break_type: "unpaid_meal", shift_id: shift_id)
    end

    expect(results.map(&:status_code).sort).to eq([ 201, 409 ])
    rejected = results.find { |r| r.status_code == 409 }
    expect(rejected.payload["code"]).to eq("already_on_break")

    TenantScope.with_company(company.id) do
      expect(TimekeepingBreak.where(shift_id: shift_id).count).to eq(1)
    end
  end

  it "preserves one completed shift when simultaneous clock_out and missed_clock_out recovery race" do
    shift_id = TenantScope.with_company(company.id) do
      build_clock.clock_in!(action_key: "conc-race-in-#{token}").payload.dig("shift", "id")
    end
    recovery_out = Time.current.floor(6)

    results = run_parallel do |side|
      if side == :a
        build_clock.clock_out!(action_key: "conc-race-out-#{token}", shift_id: shift_id)
      else
        build_clock.recover!(
          action_key: "conc-race-rec-#{token}",
          recovery_kind: "missed_clock_out",
          recovery_source: "missed_punch",
          shift_id: shift_id,
          clocked_out_at: recovery_out,
          reason: "Simultaneous recovery race"
        )
      end
    end

    expect(results.map(&:status_code).sort).to eq([ 200, 409 ])
    rejected = results.find { |r| r.status_code == 409 }
    expect(%w[not_clocked_in shift_already_completed]).to include(rejected.payload["code"])

    TenantScope.with_company(company.id) do
      expect(TimekeepingPunch.where(shift_id: shift_id, punch_type: "clock_out").count).to eq(1)
      expect(TimekeepingShift.find(shift_id).status).to eq("completed")
    end
  end

  it "preserves one shift when overlapping manual outage recoveries race concurrently" do
    t_in = 5.hours.ago.floor(6)
    t_out = 1.hour.ago.floor(6)

    results = run_parallel do |side|
      build_clock.recover!(
        action_key: "conc-ov-rec-#{side}-#{token}",
        recovery_kind: "outage_shift",
        recovery_source: "outage",
        clocked_in_at: t_in,
        clocked_out_at: t_out,
        reason: "Overlapping recovery #{side}"
      )
    end

    expect(results.map(&:status_code).sort).to eq([ 201, 409 ])
    rejected = results.find { |r| r.status_code == 409 }
    expect(rejected.payload["code"]).to eq("overlapping_shift")

    TenantScope.with_company(company.id) do
      expect(TimekeepingShift.where(company_id: company.id).count).to eq(1)
      expect(TimekeepingRecoveryEvent.where(company_id: company.id).count).to eq(1)
    end
  end

  it "preserves one consistent result when end_break and active-break missed_clock_out recovery race" do
    shift_id = nil
    break_id = nil
    TenantScope.with_company(company.id) do
      shift_id = build_clock.clock_in!(action_key: "conc-ab-in-#{token}").payload.dig("shift", "id")
      break_id = build_clock.start_break!(
        action_key: "conc-ab-start-#{token}",
        break_type: "unpaid_meal",
        shift_id: shift_id
      ).payload.dig("break", "id")
    end
    recovery_end = Time.current.floor(6)

    results = run_parallel do |side|
      if side == :a
        build_clock.end_break!(action_key: "conc-ab-end-#{token}", shift_id: shift_id, break_id: break_id)
      else
        build_clock.recover!(
          action_key: "conc-ab-rec-#{token}",
          recovery_kind: "missed_clock_out",
          recovery_source: "outage",
          shift_id: shift_id,
          clocked_out_at: recovery_end,
          active_break_id: break_id,
          active_break_ended_at: recovery_end,
          reason: "Racing active-break recovery"
        )
      end
    end

    expect(results.map(&:status_code).sort).to eq([ 200, 409 ])
    rejected = results.find { |r| r.status_code == 409 }
    expect(%w[not_clocked_in not_on_break no_active_break]).to include(rejected.payload["code"])

    TenantScope.with_company(company.id) do
      expect(TimekeepingBreak.where(shift_id: shift_id).count).to eq(1)
      expect(TimekeepingBreak.find(break_id).status).to eq("completed")
    end
  end

  it "reads shifts and linked break/recovery evidence from one consistent REPEATABLE READ snapshot" do
    shift_id = nil
    TenantScope.with_company(company.id) do
      shift_id = build_clock.clock_in!(action_key: "snap-in-#{token}").payload.dig("shift", "id")
      build_clock.start_break!(action_key: "snap-brk-in-#{token}", break_type: "unpaid_meal", shift_id: shift_id)
    end
    recovery_end = Time.current.floor(6)

    # Run status_payload concurrently with missed_clock_out active-break recovery
    # and assert the read snapshot never mixes pre-commit active shift with post-commit completed break/recovery.
    results = run_parallel do |side|
      if side == :a
        build_clock.status_payload
      else
        build_clock.recover!(
          action_key: "snap-rec-#{token}",
          recovery_kind: "missed_clock_out",
          recovery_source: "outage",
          shift_id: shift_id,
          clocked_out_at: recovery_end,
          active_break_ended_at: recovery_end,
          reason: "Concurrent snapshot consistency test"
        )
      end
    end

    status_result = results.find { |r| r.is_a?(Hash) }
    shift_view = status_result["recent_shifts"].find { |row| row["id"] == shift_id }
    expect(shift_view).to be_present
    if shift_view["status"] == "on_break"
      expect(shift_view["punches"].map { |p| p["punch_type"] }).to eq([ "clock_in" ])
      expect(shift_view["breaks"].map { |b| b["status"] }).to eq([ "active" ])
      expect(shift_view["recoveries"]).to be_empty
    else
      expect(shift_view["status"]).to eq("completed")
      expect(shift_view["punches"].map { |p| p["punch_type"] }).to eq([ "clock_in", "clock_out" ])
      expect(shift_view["breaks"].map { |b| b["status"] }).to eq([ "completed" ])
      expect(shift_view["recoveries"].length).to eq(1)
    end
  end

  it "serializes DB containment trigger reads against concurrent shift closure without permitting contradictory rows" do
    shift_id = nil
    shift_in = nil
    switch_id = nil
    subject_id = nil
    TenantScope.with_company(company.id) do
      res = build_clock.clock_in!(action_key: "db-guard-in-#{token}")
      shift_id = res.payload.dig("shift", "id").to_i
      shift_row = TimekeepingShift.find(shift_id)
      shift_in = shift_row.clocked_in_at
      switch_id = shift_row.module_switch_id
      subject_id = shift_row.clock_subject_id
    end

    close_at = (shift_in + 2.hours).floor(6)
    break_start = (shift_in + 1.hour).floor(6)
    break_end_past_close = (shift_in + 3.hours).floor(6)
    work_date = PayrollBusinessClock.date_for(break_start)
    workweek_start = work_date - work_date.wday.days

    close_locked = Queue.new
    release_close = Queue.new
    break_ready = Queue.new
    break_error = nil

    # Thread A: updates shift to completed at close_at (holding FOR NO KEY UPDATE on shift)
    # and pauses before commit while Thread B attempts to insert a completed break ending
    # AFTER close_at. Thread B's trigger acquires FOR SHARE on timekeeping_shifts, blocks
    # until Thread A commits, then sees status='completed' and clocked_out_at=close_at and
    # raises PG::CheckViolation.
    thread_a = thread_b = nil
    join_errors = []

    begin
      thread_a = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          TenantScope.with_company(company.id) do
            ActiveRecord::Base.transaction do
              ActiveRecord::Base.connection.exec_update(
                <<~SQL.squish,
                  UPDATE timekeeping_shifts
                     SET status = 'completed',
                         clocked_out_at = $1,
                         clock_out_work_date = $2,
                         worked_seconds = 7200,
                         updated_at = NOW()
                   WHERE id = $3 AND company_id = $4
                SQL
                "CloseShiftInRaceTest",
                [
                  ActiveRecord::Relation::QueryAttribute.new("clocked_out_at", close_at, ActiveRecord::Type::DateTime.new),
                  ActiveRecord::Relation::QueryAttribute.new("clock_out_work_date", PayrollBusinessClock.date_for(close_at), ActiveRecord::Type::Date.new),
                  ActiveRecord::Relation::QueryAttribute.new("id", shift_id, ActiveRecord::Type::Integer.new(limit: 8)),
                  ActiveRecord::Relation::QueryAttribute.new("company_id", company.id, ActiveRecord::Type::Integer.new(limit: 8))
                ]
              )
              close_locked << ActiveRecord::Base.connection.select_value("SELECT pg_backend_pid()").to_i
              Timeout.timeout(10) { release_close.pop }
            end
          end
        end
      end

      close_pid = Timeout.timeout(10) { close_locked.pop }

      thread_b = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          TenantScope.with_company(company.id) do
            break_ready << ActiveRecord::Base.connection.select_value("SELECT pg_backend_pid()").to_i
            begin
              TimekeepingBreak.create!(
                company_id: company.id,
                clock_subject_id: subject_id,
                employee_id: employee.id,
                shift_id: shift_id,
                module_switch_id: switch_id,
                actor_user_id: worker.id,
                employee_account_link_id: link.id,
                break_type: "paid_rest",
                capture_channel: "phone",
                status: "completed",
                started_at: break_start,
                ended_at: break_end_past_close,
                start_work_date: work_date,
                end_work_date: PayrollBusinessClock.date_for(break_end_past_close),
                workweek_started_on: workweek_start,
                timezone: PayrollBusinessClock::TIME_ZONE,
                duration_seconds: (break_end_past_close - break_start).floor,
                fully_relieved: nil,
                paid: true,
                qualifying_unpaid_meal: false,
                start_action_key: "db-guard-brk-start-#{token}",
                end_action_key: "db-guard-brk-end-#{token}",
                metadata: {}
              )
            rescue ActiveRecord::StatementInvalid => error
              break_error = error
            end
          end
        end
      end

      break_pid = Timeout.timeout(10) { break_ready.pop }
      wait_sql = ActiveRecord::Base.sanitize_sql_array([
        "SELECT ? = ANY(pg_blocking_pids(?))", close_pid, break_pid
      ])
      blocked_by_close = 250.times.any? do
        blocked = ActiveRecord::Base.connection.select_value(wait_sql)
        sleep 0.02 unless blocked
        blocked
      end
      expect(blocked_by_close).to be(true)
    ensure
      release_close << :commit
      [ thread_a, thread_b ].compact.each_with_index do |thread, idx|
        begin
          unless thread.join(15)
            thread.kill
            thread.join(5)
            join_errors << "race_worker[#{idx}] did not complete before timeout"
          end
        rescue StandardError => error
          join_errors << "race_worker[#{idx}]: #{error.class}: #{error.message}"[0, 200]
        end
      end
    end

    expect(join_errors).to eq([])
    expect(break_error).to be_a(ActiveRecord::StatementInvalid)
    expect(break_error.cause).to be_a(PG::CheckViolation)
    expect(break_error.message).to include("Timekeeping break cannot end after its shift")

    TenantScope.with_company(company.id) do
      expect(TimekeepingShift.find(shift_id).status).to eq("completed")
      expect(TimekeepingBreak.where(shift_id: shift_id).count).to eq(0)
    end
  end
end
