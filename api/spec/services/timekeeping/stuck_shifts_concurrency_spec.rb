# frozen_string_literal: true

require "rails_helper"
require "timeout"

# p2.09: when the worker (or a reviewer) clocks out at the same moment the
# 12-hour automatic close runs, exactly one clock-out survives. Both paths take
# the worker's clock subject FOR UPDATE; a third connection holds that lock so
# both requests queue behind it, then lets go. Whichever queued first wins and
# the other sees a completed shift.
RSpec.describe "Timekeeping stuck shift close races", :postgres_concurrency do
  include ActiveSupport::Testing::TimeHelpers

  self.use_transactional_tests = false

  let(:guam) { Time.find_zone("Pacific/Guam") }
  let!(:token) { SecureRandom.hex(4) }
  let!(:organization) { create(:organization, slug: "tk-stuck-org-#{token}", client_limit: 5) }
  let!(:company) do
    create(:company,
      organization: organization,
      name: "Stuck Race Demo #{token}",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "tk-stuck-demo-#{token}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "tk-stuck-demo-#{token}" })
  end
  let!(:admin) { create(:user, role: :org_admin, company: company, organization: organization, email: "tk-stuck-admin-#{token}@example.test", clerk_id: "tk_stuck_admin_#{token}") }
  let!(:employee) { create(:employee, company: company, department: nil, hire_date: Date.new(2026, 1, 1)) }
  let!(:worker_email) { "tk-stuck-worker-#{token}@demo-clock.example" }
  let!(:worker) { create(:user, role: :portal_employee, company: company, organization: organization, email: worker_email, clerk_id: "tk_stuck_worker_#{token}") }
  let!(:link) { EmployeeAccountLink.create!(company: company, employee: employee, user: worker, status: "active") }

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = worker_email
    example.run
  ensure
    travel_back
    ENV[DemoOutbound::ENV_KEY] = saved
  end

  before do
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    travel_to(guam.local(2026, 12, 5, 9, 0, 0))
    TenantScope.with_company(company.id) do
      company.client_operating_profiles.create!(
        effective_on: PayrollBusinessClock.today, version: 1, offering: "payroll_service", hours_source: "manual",
        employee_portal_enabled: true, options: { subdomain_enabled: true }
      )
      activate_employee_app!(company, actor: admin)
      ModuleSwitch.turn_on_for_demo!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: admin, expected_id: nil)
      group = TimekeepingReviewGroup.create!(company: company, name: "Front", status: "active", created_by_user: admin)
      TimekeepingReviewGroupReviewer.create!(company: company, review_group: group, user: admin, status: "active", assigned_by_user: admin,
        assigned_at: Time.current)
      subject = TimekeepingClockSubject.create!(company: company, employee: employee, subject_kind: "employee")
      TimekeepingWorkerAssignment.create!(company: company, clock_subject: subject, employee: employee, review_group: group, version: 1,
        status: "active", assigned_by_user: admin, assigned_at: Time.current)
    end
    travel_to(guam.local(2026, 12, 7, 6, 0, 0))
    @shift_id = TenantScope.with_company(company.id) { worker_clock.clock_in!(action_key: "race-in").payload.dig("shift", "id").to_i }
    travel_to(guam.local(2026, 12, 7, 19, 0, 0))
  end

  after do
    travel_back
    tables = %w[
      timekeeping_shift_auto_closures timekeeping_shift_attendances timekeeping_recovery_events timekeeping_clock_actions
      timekeeping_punches timekeeping_breaks timekeeping_shifts timekeeping_worker_assignments timekeeping_review_group_reviewers
      timekeeping_review_groups timekeeping_clock_subjects company_module_switches employee_app_activations
      client_operating_profiles employee_account_links employee_status_events employee_compensation_changes employees
    ]
    ActiveRecord::Base.connection_pool.with_connection do |conn|
      conn.transaction do
        conn.execute("SET LOCAL lock_timeout = '5s'")
        conn.execute("SET LOCAL row_security = off")
        (tables + %w[audit_logs]).each { |table| conn.execute("ALTER TABLE #{table} DISABLE TRIGGER ALL") }
        conn.execute("DELETE FROM audit_logs WHERE organization_id = #{organization.id}")
        tables.each { |table| conn.execute("DELETE FROM #{table} WHERE company_id = #{company.id}") }
        conn.execute("DELETE FROM employee_app_clerk_revocations WHERE organization_id = #{organization.id}")
        conn.execute("DELETE FROM users WHERE id IN (#{admin.id}, #{worker.id})")
        conn.execute("DELETE FROM companies WHERE id = #{company.id}")
        conn.execute("DELETE FROM organizations WHERE id = #{organization.id}")
        (tables + %w[audit_logs]).each { |table| conn.execute("ALTER TABLE #{table} ENABLE TRIGGER ALL") }
      end
    end
  end

  def worker_clock
    fresh_link = EmployeeAccountLink.find(link.id)
    Timekeeping::PhoneClock.new(context: fresh_link, actor: User.find(worker.id), link: fresh_link)
  end

  def wait_for_lock_wait(pid)
    200.times do
      waiting = ActiveRecord::Base.connection.select_value(
        ActiveRecord::Base.sanitize_sql_array([ "SELECT wait_event_type = 'Lock' FROM pg_stat_activity WHERE pid = ?", pid ])
      )
      return if waiting

      sleep 0.02
    end
    raise "backend #{pid} never waited on the clock subject lock"
  end

  # Holds the worker's clock subject FOR UPDATE, queues `first` then `second`
  # behind it, then releases the lock. Returns each block's result or error.
  def race(first, second)
    held = Queue.new
    release = Queue.new
    blocker = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        TenantScope.with_company(company.id) do
          ActiveRecord::Base.transaction do
            TimekeepingClockSubject.lock("FOR UPDATE").find_by!(company_id: company.id, employee_id: employee.id)
            held << true
            Timeout.timeout(15) { release.pop }
          end
        end
      end
    end
    Timeout.timeout(10) { held.pop }

    outcomes = [ first, second ].map do |operation|
      pid_queue = Queue.new
      thread = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do |conn|
          pid_queue << conn.select_value("SELECT pg_backend_pid()")
          TenantScope.with_company(company.id) { { result: operation.call } }
        end
      rescue StandardError => error
        { error: error }
      end
      wait_for_lock_wait(Timeout.timeout(10) { pid_queue.pop })
      thread
    end
    release << true
    Timeout.timeout(15) { blocker.join }
    outcomes.map { |thread| Timeout.timeout(15) { thread.value } }
  ensure
    release&.push(true)
  end

  def auto_close
    -> { Timekeeping::StuckShifts.new.close_overdue!(company: Company.find(company.id), shift_id: @shift_id) }
  end

  def evidence
    TenantScope.with_company(company.id) do
      shift = TimekeepingShift.find(@shift_id)
      {
        shift: shift,
        clock_out_punches: TimekeepingPunch.where(company_id: company.id, shift_id: @shift_id, punch_type: "clock_out").to_a,
        closures: TimekeepingShiftAutoClosure.where(company_id: company.id, shift_id: @shift_id).to_a
      }
    end
  end

  it "keeps the worker's clock-out when it queued first and the automatic close skips the shift" do
    worker_out, closed = race(-> { worker_clock.clock_out!(action_key: "race-out") }, auto_close)

    expect(worker_out[:error]).to be_nil
    expect(worker_out[:result].status_code).to eq(200)
    expect(closed).to eq(result: nil)
    found = evidence
    expect(found[:shift]).to be_completed
    expect(found[:shift].clocked_out_at).to eq(guam.local(2026, 12, 7, 19, 0, 0))
    expect(found[:clock_out_punches].size).to eq(1)
    expect(found[:closures]).to be_empty
  end

  it "keeps the automatic close when it queued first and refuses the worker's clock-out without changing the shift" do
    closed, worker_out = race(auto_close, -> { worker_clock.clock_out!(action_key: "race-out") })

    expect(closed[:error]).to be_nil
    expect(closed[:result]).to be_a(TimekeepingShiftAutoClosure)
    expect(worker_out[:result].status_code).to eq(409)
    expect(worker_out[:result].payload["code"]).to eq("not_clocked_in")
    found = evidence
    expect(found[:shift]).to be_completed
    expect(found[:shift].clocked_out_at).to eq(guam.local(2026, 12, 7, 18, 0, 0))
    expect(found[:clock_out_punches]).to be_empty
    expect(found[:closures].size).to eq(1)
  end

  it "lets exactly one of a worker-corrected clock-out and the automatic close survive" do
    corrected = lambda do
      worker_clock.recover!(action_key: "race-fix", recovery_kind: "missed_clock_out", recovery_source: "missed_punch",
        reason: "Forgot to clock out at 3", shift_id: @shift_id, clocked_out_at: guam.local(2026, 12, 7, 15, 0, 0).iso8601)
    end
    worker_fix, closed = race(corrected, auto_close)

    expect(worker_fix[:error]).to be_nil
    expect(worker_fix[:result].status_code).to eq(200)
    expect(closed).to eq(result: nil)
    found = evidence
    expect(found[:shift].clocked_out_at).to eq(guam.local(2026, 12, 7, 15, 0, 0))
    expect(found[:clock_out_punches].size).to eq(1)
    expect(found[:closures]).to be_empty
  end

  it "refuses a reviewer's staff-assisted clock-out that queued behind the automatic close" do
    staff_out = lambda do
      Timekeeping::StaffAssistedEntry.new.clock_out!(company: Company.find(company.id), actor: User.find(admin.id), employee_id: employee.id,
        shift_id: @shift_id, action_key: "race-staff-out", clocked_out_at: guam.local(2026, 12, 7, 14, 0, 0).iso8601,
        reason: "Worker texted that they left at 2")
    end
    closed, staff = race(auto_close, staff_out)

    expect(closed[:result]).to be_a(TimekeepingShiftAutoClosure)
    expect(staff[:error]).to be_a(Timekeeping::ShiftReview::ConflictError)
    expect(staff[:error].code).to eq("shift_not_active")
    expect(staff[:error].details).to include("auto_closed" => true)
    found = evidence
    expect(found[:shift].clocked_out_at).to eq(guam.local(2026, 12, 7, 18, 0, 0))
    expect(found[:clock_out_punches]).to be_empty
    expect(found[:closures].size).to eq(1)
  end
end
