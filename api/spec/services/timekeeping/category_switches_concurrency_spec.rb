# frozen_string_literal: true

require "rails_helper"
require "timeout"

# p3.02 (#875): a mid-shift work category switch takes the worker's clock
# subject and open shift FOR UPDATE, like a clock-out and the 12-hour
# automatic close. A third connection holds the subject lock so both requests
# queue behind it, then lets go: whichever queued first wins, the other sees
# the result, and the shift stays one shift whose segments add up to its
# worked time.
RSpec.describe "Timekeeping category switch races", :postgres_concurrency do
  include ActiveSupport::Testing::TimeHelpers

  self.use_transactional_tests = false

  let(:guam) { Time.find_zone("Pacific/Guam") }
  let!(:token) { SecureRandom.hex(4) }
  let!(:organization) { create(:organization, slug: "tk-switch-org-#{token}", client_limit: 5) }
  let!(:company) do
    create(:company,
      organization: organization,
      name: "Switch Race Demo #{token}",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "tk-switch-demo-#{token}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "tk-switch-demo-#{token}" })
  end
  let!(:admin) do
    create(:user, role: :org_admin, company: company, organization: organization, email: "tk-switch-admin-#{token}@example.test",
      clerk_id: "tk_switch_admin_#{token}")
  end
  let!(:employee) { create(:employee, company: company, department: nil, hire_date: Date.new(2026, 1, 1)) }
  let!(:worker_email) { "tk-switch-worker-#{token}@demo-clock.example" }
  let!(:worker) do
    create(:user, role: :portal_employee, company: company, organization: organization, email: worker_email, clerk_id: "tk_switch_worker_#{token}")
  end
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
    @categories = TenantScope.with_company(company.id) do
      company.client_operating_profiles.create!(
        effective_on: PayrollBusinessClock.today, version: 1, offering: "payroll_service", hours_source: "manual",
        employee_portal_enabled: true, options: { subdomain_enabled: true }
      )
      activate_employee_app!(company, actor: admin)
      ModuleSwitch.turn_on_for_demo!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: admin, expected_id: nil)
      group = TimekeepingReviewGroup.create!(company: company, name: "Front", status: "active", created_by_user: admin)
      subject = TimekeepingClockSubject.create!(company: company, employee: employee, subject_kind: "employee")
      assignment = TimekeepingWorkerAssignment.create!(company: company, clock_subject: subject, employee: employee, review_group: group,
        version: 1, status: "active", assigned_by_user: admin, assigned_at: Time.current)
      %w[Kitchen Prep Dish].to_h do |name|
        category = TimekeepingWorkCategory.create!(company: company, name: name, status: "active", created_by_user: admin)
        TimekeepingWorkerAssignmentCategory.create!(company: company, worker_assignment: assignment, work_category: category)
        [ name.downcase.to_sym, category.id ]
      end
    end
    travel_to(guam.local(2026, 12, 7, 6, 0, 0))
    @shift_id = TenantScope.with_company(company.id) { worker_clock.clock_in!(action_key: "race-in").payload.dig("shift", "id").to_i }
    travel_to(guam.local(2026, 12, 7, 10, 0, 0))
  end

  after do
    travel_back
    tables = %w[
      timekeeping_work_category_switches timekeeping_shift_auto_closures timekeeping_shift_attendances timekeeping_recovery_events
      timekeeping_clock_actions timekeeping_punches timekeeping_breaks timekeeping_shifts timekeeping_worker_assignment_categories
      timekeeping_worker_assignments timekeeping_work_categories timekeeping_review_groups timekeeping_clock_subjects
      company_module_switches employee_app_activations client_operating_profiles employee_account_links employee_status_events
      employee_compensation_changes employees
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

  def switch_to(category, key)
    -> { worker_clock.switch_work_category!(action_key: key, work_category_id: @categories.fetch(category)) }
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

  def evidence
    TenantScope.with_company(company.id) do
      shift = TimekeepingShift.includes(:breaks, :corrections, :work_category_switches, :work_choice_record).find(@shift_id)
      {
        shift: shift,
        switches: TimekeepingWorkCategorySwitch.where(company_id: company.id, shift_id: @shift_id).order(:sequence_number).to_a,
        segments: Timekeeping::CategorySwitches.segments(shift, now: Time.current)
      }
    end
  end

  it "records exactly one of two switches made at the same moment" do
    first, second = race(switch_to(:prep, "race-prep"), switch_to(:dish, "race-dish"))

    expect(first[:error]).to be_nil
    expect(first[:result].status_code).to eq(201)
    expect(second[:error]).to be_a(Timekeeping::PhoneClock::ValidationError)
    expect(second[:error].code).to eq("segment_too_short")
    found = evidence
    expect(found[:switches].map(&:to_work_category_name)).to eq([ "Prep" ])
    expect(found[:switches].first.sequence_number).to eq(1)
  end

  it "keeps a switch that queued before a clock-out, and the clock-out closes the same single shift" do
    switched, clocked_out = race(switch_to(:prep, "race-prep"), -> { worker_clock.clock_out!(action_key: "race-out") })

    expect(switched[:result].status_code).to eq(201)
    expect(clocked_out[:result].status_code).to eq(200)
    found = evidence
    expect(found[:shift]).to be_completed
    expect(TenantScope.with_company(company.id) { TimekeepingShift.where(company_id: company.id).count }).to eq(1)
    expect(found[:switches].size).to eq(1)
    expect(found[:segments].sum(&:worked_seconds)).to eq(found[:shift].worked_seconds)
  end

  it "refuses a switch that queued behind a clock-out" do
    clocked_out, switched = race(-> { worker_clock.clock_out!(action_key: "race-out") }, switch_to(:prep, "race-prep"))

    expect(clocked_out[:result].status_code).to eq(200)
    expect(switched[:error]).to be_a(Timekeeping::PhoneClock::ConflictError)
    expect(switched[:error].code).to eq("not_clocked_in")
    expect(evidence[:switches]).to be_empty
  end

  it "refuses a switch that queued behind the 12-hour automatic close" do
    travel_to(guam.local(2026, 12, 7, 19, 0, 0))
    auto_close = -> { Timekeeping::StuckShifts.new.close_overdue!(company: Company.find(company.id), shift_id: @shift_id) }
    closed, switched = race(auto_close, switch_to(:prep, "race-prep"))

    expect(closed[:result]).to be_a(TimekeepingShiftAutoClosure)
    expect(switched[:error]).to be_a(Timekeeping::PhoneClock::ConflictError)
    expect(switched[:error].code).to eq("not_clocked_in")
    found = evidence
    expect(found[:switches]).to be_empty
    expect(found[:shift].clocked_out_at).to eq(guam.local(2026, 12, 7, 18, 0, 0))
  end
end
