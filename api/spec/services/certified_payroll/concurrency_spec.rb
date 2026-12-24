# frozen_string_literal: true

require "rails_helper"
require "timeout"

# docs/certified-payroll/CALCULATION_DESIGN.md §2.4 and §10 H2, with real
# connections: every certified write and money boundary takes Company before
# any pay period, so each race below serializes with the documented winner,
# no deadlock and no half-written lines.
RSpec.describe "Certified payroll lock order (CP-1.3a §2.4)", :postgres_concurrency do
  self.use_transactional_tests = false

  let(:key) { ModuleSwitch::CERTIFIED_PAYROLL_KEY }

  before do
    @workers = []
    @releases = []
    # The employee factory adds its own department, company and organization, so cleanup removes everything newer than these.
    # certified_setup! also adds global rows (the 2026 tax table, the cash fringe rule) when they're missing.
    @baseline = %w[organizations companies tax_tables pay_component_tax_rules].to_h { |table| [ table, ActiveRecord::Base.connection.select_value("SELECT coalesce(max(id), 0) FROM #{table}").to_i ] }
    TenantScope.as_system(reason: "Certified concurrency fixture") do
      setup = certified_setup!(name: "Certified Race #{SecureRandom.hex(3)}", fixture_key: "certified-race-#{SecureRandom.hex(3)}")
      @organization, @company, @admin = setup.values_at(:organization, :company, :admin)
      @activation = open_certified_switch!(@company, @admin)
      @j2 = j2_setup!(@company, @admin)
      @worker = joaquin!(@company)
      @run = weekly_run!(@company)
      certified_entries!(@run, @worker, @admin, (8..12).map { |day| [ format("2026-06-%02d", day), 8, @j2.fetch(:project), @j2.fetch(:carpenter) ] })
    end
  end

  after do
    finish_workers
    connection = ActiveRecord::Base.connection
    connection.transaction do
      connection.execute("SET LOCAL session_replication_role = replica")
      tables = connection.select_values(<<~SQL)
        SELECT table_name FROM information_schema.columns
        WHERE table_schema = current_schema() AND column_name = 'company_id' AND table_name NOT LIKE 'pg_%'
          AND table_name IN (SELECT table_name FROM information_schema.tables WHERE table_type = 'BASE TABLE' AND table_schema = current_schema())
      SQL
      company_ids = connection.select_values("SELECT id FROM companies WHERE id > #{@baseline.fetch('companies')}").map(&:to_i)
      organization_ids = connection.select_values("SELECT id FROM organizations WHERE id > #{@baseline.fetch('organizations')}").map(&:to_i)
      if company_ids.any?
        tables.each { |table| connection.execute("DELETE FROM #{connection.quote_table_name(table)} WHERE company_id IN (#{company_ids.join(',')})") }
        connection.execute("DELETE FROM users WHERE company_id IN (#{company_ids.join(',')})")
        connection.execute("DELETE FROM companies WHERE id IN (#{company_ids.join(',')})")
      end
      %w[tax_tables pay_component_tax_rules].each { |table| connection.execute("DELETE FROM #{table} WHERE id > #{@baseline.fetch(table)}") }
      if organization_ids.any?
        connection.execute("DELETE FROM users WHERE organization_id IN (#{organization_ids.join(',')})")
        connection.execute("DELETE FROM organizations WHERE id IN (#{organization_ids.join(',')})")
      end
    end
  end

  def finish_workers
    @releases.each { |release| release << true }
    @workers.each do |thread|
      next if thread.join(10)

      thread.kill
      thread.join(5)
    end
  end

  def worker(results, label)
    thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |connection|
        Thread.current[:pid] = connection.select_value("SELECT pg_backend_pid()")
        TenantScope.as_system(reason: "Certified concurrency worker") { results << [ label, :ok, yield ] }
      rescue StandardError => error
        results << [ label, :error, error ]
      end
    end
    @workers << thread
    thread
  end

  def wait_until_blocked(thread)
    Timeout.timeout(10) do
      loop do
        pid = thread[:pid]
        break if pid && ActiveRecord::Base.connection.select_value("SELECT wait_event_type = 'Lock' FROM pg_stat_activity WHERE pid = #{pid.to_i}")

        sleep 0.02
      end
    end
  end

  # Pauses the first call of target.method (inside the caller's locks) until released.
  def pause_first(target, method, any_instance: false)
    ready = Queue.new
    release = Queue.new.tap { |queue| @releases << queue }
    paused = false
    mutex = Mutex.new
    wrapper = lambda do |original, *args, **kwargs, &block|
      first = mutex.synchronize { paused ? false : (paused = true) }
      if first
        ready << true
        release.pop
      end
      original.call(*args, **kwargs, &block)
    end
    any_instance ? allow_any_instance_of(target).to(receive(method).and_wrap_original(&wrapper)) : allow(target).to(receive(method).and_wrap_original(&wrapper))
    [ ready, release ]
  end

  def results_of(threads, results)
    threads.each { |thread| Timeout.timeout(20) { thread.join } }
    Array.new(threads.size) { results.pop }.to_h { |label, status, value| [ label, [ status, value ] ] }
  end

  def calculate = TenantScope.as_system(reason: "Spec") { certified_calculate!(PayPeriod.find(@run.id), Employee.find(@worker.id)) }

  def approve(run = @run) = PayPeriodLifecycleService.new(pay_period: PayPeriod.find(run.id), actor: @admin).approve!

  def turn_off = ModuleSwitch.turn_off!(Company.find(@company.id), key, actor: @admin, expected_id: @activation.id, reason: "Rehearsal finished")

  it "1: a turn-off waits for a running calculation, whose lines carry the activation that was open" do
    ready, release = pause_first(CertifiedPayroll::WeeklyCalculation, :call, any_instance: true)
    results = Queue.new
    calc = worker(results, :calc) { calculate }
    Timeout.timeout(10) { ready.pop }
    off = worker(results, :off) { turn_off }
    wait_until_blocked(off)
    release << true
    outcome = results_of([ calc, off ], results)

    expect(outcome.values.map(&:first)).to eq(%i[ok ok])
    expect(PayrollItemCertifiedLine.where(pay_period_id: @run.id).distinct.pluck(:company_module_switch_id)).to eq([ @activation.id ])
    expect(CompanyModuleSwitch.find(@activation.id).turned_off_at).to be_present
  end

  it "1: a calculation that starts after the turn-off takes today's path and leaves no lines" do
    turn_off
    item = calculate
    expect([ item.certified_lines.count, item.certified_calculated_at, item.gross_pay.to_d ]).to eq([ 0, nil, 0 ])
  end

  it "2: a turn-off during approve waits, then approve's result stands; a turn-off first makes approve block" do
    calculate
    ready, release = pause_first(CertifiedPayroll::FinalGate, :check!, any_instance: true)
    results = Queue.new
    approving = worker(results, :approve) { approve }
    Timeout.timeout(10) { ready.pop }
    off = worker(results, :off) { turn_off }
    wait_until_blocked(off)
    release << true
    outcome = results_of([ approving, off ], results)
    expect(outcome.values.map(&:first)).to eq(%i[ok ok])
    expect(PayPeriod.find(@run.id)).to be_approved
    expect(PayrollItemCertifiedLine.where(pay_period_id: @run.id).count).to eq(5)

    PayPeriodLifecycleService.new(pay_period: PayPeriod.find(@run.id), actor: @admin).unapprove!(reason: "Approve again after the switch went off")
    expect { approve }.to raise_error(PayPeriodLifecycleService::InvalidTransitionError, /Turn certified payroll back on/)
  end

  it "3: a rate edit during approve waits and is then refused as 409; an edit first makes approve find the stale line" do
    calculate
    rate = CertifiedPayrollWdRate.find_by!(classification_id: @j2.fetch(:carpenter).id)
    ready, release = pause_first(CertifiedPayroll::FinalGate, :check!, any_instance: true)
    results = Queue.new
    approving = worker(results, :approve) { approve }
    Timeout.timeout(10) { ready.pop }
    edit = worker(results, :edit) do
      CertifiedPayroll::WageDeterminationSetup.update_rate!(rate: CertifiedPayrollWdRate.find(rate.id), actor: @admin, attrs: { fringe_hourly_rate: "1.50" })
    end
    wait_until_blocked(edit)
    release << true
    outcome = results_of([ approving, edit ], results)
    expect(outcome.fetch(:approve).first).to eq(:ok)
    expect(outcome.fetch(:edit)).to match([ :error, an_instance_of(CertifiedPayroll::Setup::Conflict) ])

    PayPeriodLifecycleService.new(pay_period: PayPeriod.find(@run.id), actor: @admin).unapprove!(reason: "Edit the rate first this time")
    CertifiedPayroll::WageDeterminationSetup.update_rate!(rate: rate.reload, actor: @admin, attrs: { fringe_hourly_rate: "1.50" })
    expect { approve }.to raise_error(PayPeriodLifecycleService::InvalidTransitionError, /changed after this payroll was calculated/)
  end

  it "4: TimeEntries.replace! during a calculation waits on Company and then invalidates the run" do
    ready, release = pause_first(CertifiedPayroll::WeeklyCalculation, :call, any_instance: true)
    results = Queue.new
    calc = worker(results, :calc) { calculate }
    Timeout.timeout(10) { ready.pop }
    replace = worker(results, :replace) do
      CertifiedPayroll::TimeEntries.replace!(pay_period: PayPeriod.find(@run.id), employee_ids: [ @worker.id ], actor: @admin, source_type: "manual_entry") do
        [ CertifiedPayroll::TimeEntries::Line.new(line: 1, employee_id: @worker.id, work_date: "2026-06-08", hours_worked: "8",
          project_id: @j2.fetch(:project).id, classification_id: @j2.fetch(:carpenter).id, errors: [], warnings: []) ]
      end
    end
    wait_until_blocked(replace)
    release << true
    outcome = results_of([ calc, replace ], results)
    expect(outcome.values.map(&:first)).to eq(%i[ok ok])
    expect(PayPeriod.find(@run.id)).to be_draft
    expect(PayrollItemCertifiedLine.where(pay_period_id: @run.id)).to be_empty # The replaced entries took their lines with them.
  end

  it "5: two calculations of one run serialize, and the final lines equal one calculation" do
    single = CertifiedPayroll::Lines.saved(calculate).map(&:canonical)
    PayrollItemCertifiedLine.where(pay_period_id: @run.id).delete_all
    ready, release = pause_first(CertifiedPayroll::WeeklyCalculation, :call, any_instance: true)
    results = Queue.new
    first = worker(results, :first) { calculate }
    Timeout.timeout(10) { ready.pop }
    second = worker(results, :second) { calculate }
    wait_until_blocked(second)
    release << true
    outcome = results_of([ first, second ], results)
    expect(outcome.values.map(&:first)).to eq(%i[ok ok])
    expect(CertifiedPayroll::Lines.saved(PayrollItem.find_by!(pay_period_id: @run.id)).map(&:canonical)).to eq(single)
  end

  it "6: an approved run edited through the release wrapper is released and its lines rebuilt" do
    calculate
    approve
    expect(PayrollFrozenLines.release!(PayPeriod.find(@run.id), reason: "A payroll employee row was recalculated after approval.")).to be(true)
    expect { calculate }.not_to raise_error
    expect(PayrollItemCertifiedLine.where(pay_period_id: @run.id).count).to eq(5)
  end

  it "7: two paychecks in one covered week approved concurrently are both blocked by G6, in either order" do
    calculate
    sibling = TenantScope.as_system(reason: "Spec") { weekly_run!(@company, "2026-06-12", "2026-06-13", "2026-06-19", run_purpose: "bonus") }
    other_item = TenantScope.as_system(reason: "Spec") { certified_calculate!(sibling, @worker, hours_worked: 2) }
    expect(other_item.gross_pay.to_d).to eq(30)
    ready, release = pause_first(CertifiedPayroll::FinalGate, :check!, any_instance: true)
    results = Queue.new
    first = worker(results, :regular) { approve(@run) }
    Timeout.timeout(10) { ready.pop }
    second = worker(results, :sibling) { approve(sibling) }
    wait_until_blocked(second)
    release << true
    outcome = results_of([ first, second ], results)
    expect(outcome.values.map(&:first)).to eq(%i[error error])
    expect(outcome.values.map { |_, error| error.message }).to all(match(/is on two payrolls|worked 42.00 hours/))
  end

  it "8: a correction issue racing an approval sees the approval's result and refuses to push the week over 40" do
    TenantScope.as_system(reason: "Spec") { certified_commit!(PayPeriod.find(@run.id).tap { calculate }, @admin) }
    ordinary = TenantScope.as_system(reason: "Spec") { weekly_run!(@company, "2026-06-14", "2026-06-20", "2026-06-26") }
    TenantScope.as_system(reason: "Spec") { certified_calculate!(ordinary, @worker, hours_worked: 8) }
    ready, release = pause_first(CertifiedPayroll::FinalGate, :check!, any_instance: true)
    results = Queue.new
    approving = worker(results, :approve) { approve(ordinary) }
    Timeout.timeout(10) { ready.pop }
    issue = worker(results, :issue) do
      IssueCorrectivePaycheckService.issue!(original_pay_period: PayPeriod.find(@run.id), employee: Employee.find(@worker.id),
        corrected_inputs: { bonus: 10 }, pay_date: Date.new(2026, 6, 26), reason: "Add the missed safety bonus", actor: @admin)
    end
    wait_until_blocked(issue)
    release << true
    outcome = results_of([ approving, issue ], results)
    expect(outcome.values.map(&:first)).to eq(%i[ok ok]) # A bonus adds no hours; both serialize on Company.
    expect(PayPeriod.find(ordinary.id)).to be_approved
  end

  it "9: two builds of one week's report (CP-1.5) serialize on the project; one takes the number, the other is refused" do
    TenantScope.as_system(reason: "Spec") { certified_commit!(PayPeriod.find(@run.id).tap { calculate }, @admin) }
    project_id = @j2.fetch(:project).id
    build = lambda do
      CertifiedPayroll::Reports.build!(project: CertifiedPayrollProject.find(project_id), week_starting_on: "2026-06-07", actor: User.find(@admin.id))
    end
    ready, release = pause_first(CertifiedPayroll::ReportBuilder, :build!, any_instance: true)
    results = Queue.new
    first = worker(results, :first) { build.call.payroll_sequence_number }
    Timeout.timeout(10) { ready.pop }
    second = worker(results, :second) { build.call.payroll_sequence_number }
    wait_until_blocked(second)
    release << true
    outcome = results_of([ first, second ], results)

    expect(outcome.fetch(:first)).to eq([ :ok, 1 ])
    expect(outcome.fetch(:second).first).to eq(:error)
    expect(outcome.fetch(:second).last).to be_a(CertifiedPayroll::Setup::Conflict).and(have_attributes(message: /already covers this week/))
    TenantScope.as_system(reason: "Spec") do
      expect(CertifiedPayrollReport.where(project_id: project_id).count).to eq(1)
      expect(CertifiedPayrollProject.find(project_id).next_payroll_sequence_number).to eq(2)
    end
  end
end
