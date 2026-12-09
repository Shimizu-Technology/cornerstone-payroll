# frozen_string_literal: true

require "rails_helper"
require "timeout"

# docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §3.1 and §8: the ledger invariants
# hold under concurrent writes, and a loan write racing ModuleSwitch.turn_off!
# either lands first (and turn-off refuses) or finds the switch off.
RSpec.describe "Loan schedule concurrency", :postgres_concurrency do
  self.use_transactional_tests = false

  let(:key) { LoanSchedules::SCHEDULE_KEY }

  before do
    @workers = []
    @releases = []
    token = SecureRandom.hex(4)
    @organization = Organization.create!(name: "Loan Schedule Concurrency #{token}")
    @company = create(:company, organization: @organization, name: "Loan Schedule Co #{token}")
    @actor = create(:user, company: @company, organization: @organization, role: "org_admin",
      email: "loan-schedule-#{token}@example.test")
    @department = Department.create!(company: @company, name: "Loan schedules #{token}")
    @employee = create(:employee, company: @company, department: @department)
    @loan = EmployeeLoan.create!(employee: @employee, company: @company, name: "Truck loan", original_amount: 1_000,
      current_balance: 1_000, opening_balance: 1_000, balance_as_of: Date.new(2024, 1, 1), payment_amount: 100,
      first_deduction_date: Date.new(2024, 1, 1))
    @schedule = create(:company_pay_schedule, company: @company, confirmed_by: @actor, effective_on: Date.new(2024, 1, 1))
  end

  after do
    finish_workers
    ActiveRecord::Base.transaction do
      connection = ActiveRecord::Base.connection
      with_trigger_disabled(connection, "employee_loan_schedule_entries", "employee_loan_schedule_entries_append_only") do
        EmployeeLoanScheduleEntry.where(company_id: @company.id).delete_all
      end
      PayPeriod.where(company_id: @company.id).delete_all
      LoanTransaction.where(employee_loan_id: @loan.id).delete_all
      EmployeeLoan.where(company_id: @company.id).delete_all
      EmployeeCompensationChange.where(employee_id: @employee.id).delete_all
      Employee.where(company_id: @company.id).delete_all
      Department.where(company_id: @company.id).delete_all
      with_trigger_disabled(connection, "company_module_switches", "company_module_switches_close_once") do
        CompanyModuleSwitch.where(company_id: @company.id).delete_all
      end
      CompanyPaySchedule.where(company_id: @company.id).delete_all
      with_audit_log_owner_escape_hatch { AuditLog.where(company_id: @company.id).delete_all }
      CompanyAssignment.where(user_id: User.where(company_id: @company.id).select(:id)).delete_all
      User.where(company_id: @company.id).delete_all
      Company.where(id: @company.id).delete_all
      Organization.where(id: @organization.id).delete_all
    end
  end

  # Both tables keep their history; only this cleanup, as the table owner and
  # inside one transaction, lifts the guard.
  def with_trigger_disabled(connection, table, trigger)
    connection.execute("ALTER TABLE #{table} DISABLE TRIGGER #{trigger}")
    yield
    connection.execute("ALTER TABLE #{table} ENABLE TRIGGER #{trigger}")
  end

  # A failed example can leave a worker paused in release.pop with an open
  # transaction. Release every paused worker, give each time to finish, and
  # stop any that still can't, so the cleanup below always runs.
  def finish_workers
    @releases.each { |release| release << true }
    @workers.each do |thread|
      next if thread.join(10)

      thread.kill
      thread.join(5)
    end
  end

  def release_queue
    Queue.new.tap { |release| @releases << release }
  end

  def worker(results)
    thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |connection|
        Thread.current[:pid] = connection.select_value("SELECT pg_backend_pid()")
        results << [ :ok, yield ]
      rescue StandardError => error
        results << [ :error, error ]
      end
    end
    @workers << thread
    thread
  end

  # Waits until the thread's database session is blocked on a lock.
  def wait_until_blocked(thread)
    Timeout.timeout(10) do
      loop do
        pid = thread[:pid]
        blocked = pid && ActiveRecord::Base.connection.select_value(
          "SELECT wait_event_type = 'Lock' FROM pg_stat_activity WHERE pid = #{pid.to_i}"
        )
        break if blocked

        sleep 0.02
      end
    end
  end

  def pause_first(target, method)
    ready = Queue.new
    release = release_queue
    paused = false
    mutex = Mutex.new
    allow(target).to receive(method).and_wrap_original do |original, *args, **kwargs|
      first = mutex.synchronize { paused ? false : (paused = true) }
      if first
        ready << true
        release.pop
      end
      original.call(*args, **kwargs)
    end
    [ ready, release ]
  end

  it "keeps owed at or above zero when two writes race for the same carried amount" do
    period = create(:pay_period, company: @company)
    LoanSchedules::Ledger.append!(@loan, entry_type: "due", amount: 100, due_month: Date.new(2024, 1, 1),
      slot_pay_date: period.pay_date, pay_period: period)
    ready, release = pause_first(LoanSchedules::Ledger, :check_invariants!)
    results = Queue.new
    waive = lambda do
      LoanSchedules::Ledger.append!(EmployeeLoan.find(@loan.id), entry_type: "waiver", amount: 80,
        reason: "Approved hardship waiver", recorded_by: @actor)
    end

    first = worker(results, &waive)
    Timeout.timeout(10) { ready.pop }
    second = worker(results, &waive)
    wait_until_blocked(second)
    release << true
    [ first, second ].each { |thread| Timeout.timeout(10) { thread.join } }

    outcomes = 2.times.map { results.pop }
    expect(outcomes.map(&:first)).to contain_exactly(:ok, :error)
    expect(outcomes.find { |status, _| status == :error }.last).to be_a(LoanSchedules::Ledger::InvariantViolation)
    expect(LoanSchedules::Ledger.owed(@loan)).to eq(20)
    expect(EmployeeLoanScheduleEntry.where(employee_loan_id: @loan.id, entry_type: "waiver").count).to eq(1)
  end

  it "keeps owed within the balance when a due races a payment that lowers the balance" do
    period = create(:pay_period, company: @company)
    @loan.update!(current_balance: 150)
    ready, release = pause_first(LoanSchedules::Ledger, :check_invariants!)
    results = Queue.new

    due = worker(results) do
      LoanSchedules::Ledger.append!(EmployeeLoan.find(@loan.id), entry_type: "due", amount: 100,
        due_month: Date.new(2024, 1, 1), slot_pay_date: period.pay_date, pay_period: period)
    end
    Timeout.timeout(10) { ready.pop }
    payment = worker(results) do
      # A payment that isn't applied to the carry lowers only the balance; it
      # must wait for the due and then fail the owed <= balance check.
      EmployeeLoan.transaction do
        loan = EmployeeLoan.lock.find(@loan.id)
        loan.update!(current_balance: 60)
        LoanSchedules::Ledger.check_invariants!(loan)
      end
    end
    wait_until_blocked(payment)
    release << true
    [ due, payment ].each { |thread| Timeout.timeout(10) { thread.join } }

    outcomes = 2.times.map { results.pop }
    expect(outcomes.map(&:first)).to contain_exactly(:ok, :error)
    expect(@loan.reload.current_balance).to eq(150)
    expect(LoanSchedules::Ledger.owed(@loan)).to eq(100)
  end

  describe "a loan write racing turn-off (R2-S3)" do
    before { @activation = ModuleSwitch.turn_on!(@company, key, actor: @actor, expected_id: nil,
      checks: ModuleSwitch::CHECKS.fetch(key).transform_values { "Verified on a synthetic company" }) }

    def turn_off
      ModuleSwitch.turn_off!(Company.find(@company.id), key, actor: User.find(@actor.id), expected_id: @activation.id,
        reason: "Pause the rollout")
    end

    it "makes turn-off wait for the write, then refuse" do
      ready = Queue.new
      release = release_queue
      results = Queue.new
      writer = worker(results) do
        LoanSchedules.with_open_switch!(Company.find(@company.id)) do
          EmployeeLoan.find(@loan.id).update!(deduction_schedule: LoanSchedules::SECOND_PAYDAY_OF_MONTH)
          ready << true
          release.pop
          :written
        end
      end
      Timeout.timeout(10) { ready.pop }
      switch_off = worker(results) { turn_off }
      wait_until_blocked(switch_off)
      release << true
      [ writer, switch_off ].each { |thread| Timeout.timeout(10) { thread.join } }

      outcomes = 2.times.map { results.pop }
      expect(outcomes).to include([ :ok, :written ])
      error = outcomes.find { |status, _| status == :error }&.last
      expect(error).to be_a(ModuleSwitch::Invalid)
      expect(error.message).to include("1 loan is still on the second payday of the month")
      expect(ModuleSwitch.on?(@company, key)).to be(true)
    end

    it "makes a write that waited on turn-off raise Off" do
      ready, release = pause_first(ModuleSwitch, :validate_turn_off!)
      results = Queue.new
      switch_off = worker(results) { turn_off }
      Timeout.timeout(10) { ready.pop }
      writer = worker(results) do
        LoanSchedules.with_open_switch!(Company.find(@company.id)) do
          EmployeeLoan.find(@loan.id).update!(deduction_schedule: LoanSchedules::SECOND_PAYDAY_OF_MONTH)
          :written
        end
      end
      wait_until_blocked(writer)
      release << true
      [ switch_off, writer ].each { |thread| Timeout.timeout(10) { thread.join } }

      outcomes = 2.times.map { results.pop }
      expect(outcomes.map(&:first)).to contain_exactly(:ok, :error)
      expect(outcomes.find { |status, _| status == :error }.last).to be_a(ModuleSwitch::Off)
      expect(@loan.reload.deduction_schedule).to eq(LoanSchedules::EVERY_PAYDAY)
      expect(ModuleSwitch.on?(@company, key)).to be(false)
    end

    it "holds the activation for a write on an every-payday loan without raising (R3-S2)" do
      ready = Queue.new
      release = release_queue
      results = Queue.new
      writer = worker(results) do
        LoanSchedules.with_schedule_locks(Company.find(@company.id)) do |locked|
          ready << locked.fetch(:activation)&.id
          release.pop
          :written
        end
      end
      expect(Timeout.timeout(10) { ready.pop }).to eq(@activation.id)
      switch_off = worker(results) { turn_off }
      wait_until_blocked(switch_off)
      release << true
      [ writer, switch_off ].each { |thread| Timeout.timeout(10) { thread.join } }

      expect(2.times.map { results.pop }.map(&:first)).to eq(%i[ok ok])
      expect(ModuleSwitch.on?(@company, key)).to be(false)
      LoanSchedules.with_schedule_locks(@company) { |locked| expect(locked.fetch(:activation)).to be_nil }
    end
  end
end
