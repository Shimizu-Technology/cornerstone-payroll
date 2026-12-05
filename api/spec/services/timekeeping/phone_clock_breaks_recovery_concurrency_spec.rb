# frozen_string_literal: true

require "rails_helper"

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
        AuditLog.where(organization_id: organization.id).delete_all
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
    t1 = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        barrier << :ready
        go.pop
        TenantScope.with_company(company.id) { block_a.call(:a) }
      end
    end
    t2 = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        barrier << :ready
        go.pop
        TenantScope.with_company(company.id) { block_a.call(:b) }
      end
    end
    2.times { barrier.pop }
    2.times { go << :go }
    [ t1.value, t2.value ]
  end

  def build_clock
    Timekeeping::PhoneClock.new(context: link, actor: worker, link: link)
  end

  it "preserves one break when concurrent break_start requests race with distinct keys" do
    shift_id = TenantScope.with_company(company.id) do
      build_clock.clock_in!(action_key: "conc-in-#{token}").payload.dig("shift", "id")
    end

    results = run_parallel do |side|
      build_clock.start_break!(action_key: "conc-brk-#{side}-#{token}", break_type: "paid_rest", shift_id: shift_id)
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
end
