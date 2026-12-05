# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe "Timekeeping phone clock concurrency and lock order", :postgres_concurrency do
  self.use_transactional_tests = false

  let!(:company) { create(:company) }
  let!(:admin) { create(:user, role: :org_admin, company: company, organization: company.organization, clerk_id: "tk_admin_#{SecureRandom.hex(6)}") }
  let!(:employee) { create(:employee, company: company, department: nil, hire_date: Date.new(2026, 1, 1)) }
  let!(:worker) { create(:user, role: :portal_employee, company: company, organization: company.organization, clerk_id: "tk_worker_#{SecureRandom.hex(6)}") }
  let!(:link) { EmployeeAccountLink.create!(company: company, employee: employee, user: worker, status: "active") }

  before do
    TenantScope.with_company(company.id) do
      company.client_operating_profiles.create!(
        effective_on: PayrollBusinessClock.today,
        version: 1,
        offering: "payroll_service",
        hours_source: "manual",
        employee_portal_enabled: true
      )
      activate_employee_app!(company, actor: admin)
      ModuleSwitch.turn_on!(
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

        AuditLog.where(company_id: company.id).delete_all
        TimekeepingClockAction.where(company_id: company.id).delete_all
        TimekeepingPunch.where(company_id: company.id).delete_all
        TimekeepingShift.where(company_id: company.id).delete_all
        TimekeepingClockSubject.where(company_id: company.id).delete_all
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
        Organization.where(id: company.organization_id).delete_all
      end
    end
  end

  def service_for_worker
    fresh_link = EmployeeAccountLink.find(link.id)
    fresh_user = User.find(worker.id)
    Timekeeping::PhoneClock.new(context: fresh_link, actor: fresh_user, link: fresh_link)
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

  it "keeps exactly one active shift under parallel conflicting clock-in starts" do
    outcomes = run_parallel do |index|
      begin
        [ :ok, service_for_worker.clock_in!(action_key: "ck-parallel-diff-#{index}") ]
      rescue Timekeeping::PhoneClock::ConflictError => error
        [ :conflict, error.code ]
      end
    end

    expect(outcomes.map(&:first)).to contain_exactly(:ok, :conflict)
    conflict = outcomes.find { |kind, _| kind == :conflict }
    expect(conflict.last).to eq("already_clocked_in")

    TenantScope.with_company(company.id) do
      expect(TimekeepingShift.where(company_id: company.id).active.count).to eq(1)
      expect(TimekeepingPunch.where(company_id: company.id).count).to eq(1)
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
end
