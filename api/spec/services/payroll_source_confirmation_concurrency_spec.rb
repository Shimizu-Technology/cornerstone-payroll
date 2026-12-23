# frozen_string_literal: true

require "rails_helper"
require "timeout"

# W-F PR 2, design section 6 "Concurrency", on real connections: the time
# confirmation against itself, a native edit and a print, and the hold rule's
# lock-first fence against a company's first clock subject and shift.
RSpec.describe "Payroll time confirmation concurrency", :postgres_concurrency, type: :service do
  include PayrollSourceFreshnessFixture
  include ActiveSupport::Testing::TimeHelpers

  self.use_transactional_tests = false

  let!(:verification_tables) { ensure_verified_test_tax_years(2026) }
  let!(:organization) { create(:organization, name: "Confirmation Concurrency #{SecureRandom.hex(4)}") }
  let!(:company) { native_company!(organization: organization) }
  let!(:admin) { create(:user, company: company, organization: organization, role: "admin", name: "Concurrency Admin") }
  let!(:org_admin) { create(:user, company: company, organization: organization, role: "org_admin", name: "Concurrency Orgadmin") }
  let!(:employee) { native_employee!(company) }
  let!(:activation) { native_activation!(company, admin) }
  # Committed before anyone had a clock subject: no commit seal.
  let!(:period) do
    calculated_native_period!(company: company, employee: employee, actor: admin).tap do |run|
      TenantScope.with_company(company.id) do
        lifecycle(run, admin).approve!
        lifecycle(run.reload, admin).commit!
      end
    end
  end

  around do |example|
    previous = ENV.fetch("PAYROLL_SOURCE_HOLD_RULE", nil)
    ENV["PAYROLL_SOURCE_HOLD_RULE"] = "on"
    example.run
  ensure
    previous.nil? ? ENV.delete("PAYROLL_SOURCE_HOLD_RULE") : ENV["PAYROLL_SOURCE_HOLD_RULE"] = previous
  end

  before { travel_to Time.find_zone!("Pacific/Guam").local(2026, 11, 18, 9) }

  after do
    travel_back
    cleanup!
    verification_tables.each(&:destroy!)
  end

  def subject_row
    @subject_row ||= clock_subject!(company, employee)
  end

  def time_on_dates!
    native_shift!(company: company, subject: subject_row, activation: activation, work_date: Date.new(2026, 11, 10))
  end

  def expected_digest
    TenantScope.with_company(company.id) { PayrollSourceFreshness.new(PayPeriod.find(period.id)).status_payload.fetch("expected_source_digest") }
  end

  def confirm_thread(results, label, digest:, key:, backend_pid: nil)
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        backend_pid << ActiveRecord::Base.connection.select_value("SELECT pg_backend_pid()") if backend_pid
        TenantScope.with_company(company.id) do
          PayrollSourceFreshness.new(PayPeriod.find(period.id)).confirm_release!(actor: User.find(org_admin.id),
            expected_source_digest: digest, decisions: [ { "employee_id" => employee.id, "decision" => "already_paid" } ],
            reason: "Checked the timesheets against the paid hours", idempotency_key: key)
        end
        results << [ :ok, label ]
      rescue StandardError => e
        results << [ :error, label, e ]
      end
    end
  end

  def print_thread(results, backend_pid: nil)
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        backend_pid << ActiveRecord::Base.connection.select_value("SELECT pg_backend_pid()") if backend_pid
        TenantScope.with_company(company.id) do
          PayrollItem.find(period.payroll_items.first.id).mark_printed!(user: User.find(admin.id))
        end
        results << [ :ok, :printed ]
      rescue StandardError => e
        results << [ :error, :printed, e ]
      end
    end
  end

  # Pauses the first confirmation after it holds every lock, right before it writes.
  def pause_confirmation_write
    paused = Queue.new
    resume = Queue.new
    calls = 0
    allow_any_instance_of(PayrollSourceFreshness).to receive(:record_confirmation!).and_wrap_original do |original, **kwargs|
      if (calls += 1) == 1
        paused << true
        resume.pop(timeout: 10)
      end
      original.call(**kwargs)
    end
    [ paused, resume ]
  end

  it "records one confirmation when two arrive at once, and answers the other with a conflict" do
    time_on_dates!
    digest = expected_digest
    paused, resume = pause_confirmation_write
    results = Queue.new
    second_pid = Queue.new

    first = confirm_thread(results, :first, digest: digest, key: "race-first-1")
    second = nil
    begin
      Timeout.timeout(5) { paused.pop }
      second = confirm_thread(results, :second, digest: digest, key: "race-second-1", backend_pid: second_pid)
      wait_for_database_lock!(Timeout.timeout(5) { second_pid.pop })
      expect(second.join(0.2)).to be_nil
    ensure
      resume << true
      [ first, second ].compact.each { |thread| Timeout.timeout(15) { thread.join } }
    end

    outcomes = 2.times.map { results.pop }
    expect(outcomes).to include([ :ok, :first ])
    error = outcomes.find { |row| row.first == :error }&.last
    expect(error).to be_a(PayrollSourceFreshness::ConfirmationError)
    expect(error.code).to eq("payroll_time_already_confirmed")
    expect(PayrollSourceSeal.where(pay_period_id: period.id, stage: "release_confirmation").count).to eq(1)
  end

  it "makes a confirmation wait for a native edit holding the subject, then refuses the stale list" do
    time_on_dates!
    digest = expected_digest
    fence_held = Queue.new
    release_writer = Queue.new
    confirm_pid = Queue.new
    results = Queue.new

    writer = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        TenantScope.with_company(company.id) do
          TimekeepingClockSubject.transaction do
            Organization.lock("FOR SHARE").find(organization.id)
            Company.lock("FOR SHARE").find(company.id)
            locked = TimekeepingClockSubject.lock("FOR UPDATE").find(subject_row.id)
            fence_held << true
            release_writer.pop(timeout: 10)
            native_shift!(company: company, subject: locked, activation: activation, work_date: Date.new(2026, 11, 12))
          end
        end
        results << [ :ok, :native_edit ]
      rescue StandardError => e
        results << [ :error, :native_edit, e ]
      end
    end
    confirm = nil
    begin
      Timeout.timeout(5) { fence_held.pop }
      confirm = confirm_thread(results, :confirm, digest: digest, key: "race-edit-1", backend_pid: confirm_pid)
      wait_for_database_lock!(Timeout.timeout(5) { confirm_pid.pop })
      expect(confirm.join(0.2)).to be_nil
    ensure
      release_writer << true
      [ writer, confirm ].compact.each { |thread| Timeout.timeout(15) { thread.join } }
    end

    outcomes = 2.times.map { results.pop }
    expect(outcomes).to include([ :ok, :native_edit ])
    error = outcomes.find { |row| row.first == :error }&.last
    expect(error).to be_a(PayrollSourceFreshness::StaleError)
    expect(error.code).to eq("payroll_source_changed_again")
    expect(PayrollSourceSeal.where(pay_period_id: period.id)).to be_empty
  end

  it "makes a print wait for a confirmation in progress, then print on the confirmed run" do
    time_on_dates!
    digest = expected_digest
    paused, resume = pause_confirmation_write
    results = Queue.new
    print_pid = Queue.new

    confirm = confirm_thread(results, :confirm, digest: digest, key: "race-print-1")
    print = nil
    begin
      Timeout.timeout(5) { paused.pop }
      print = print_thread(results, backend_pid: print_pid)
      wait_for_database_lock!(Timeout.timeout(5) { print_pid.pop })
      expect(print.join(0.2)).to be_nil
    ensure
      resume << true
      [ confirm, print ].compact.each { |thread| Timeout.timeout(15) { thread.join } }
    end

    expect(2.times.map { results.pop }).to contain_exactly([ :ok, :confirm ], [ :ok, :printed ])
    expect(CheckEvent.joins(:payroll_item).where(payroll_items: { pay_period_id: period.id }, event_type: "printed")).to exist
  end

  it "makes a print wait for a company's first clock subject and shift, then hold the run" do
    # Phone clock is on (the fixture's activation), and nobody has a clock subject yet.
    expect(PayrollSourceFreshness.release_fence_locks?(company.id)).to be(true)
    expect(TimekeepingClockSubject.where(company_id: company.id)).to be_empty
    fence_held = Queue.new
    release_writer = Queue.new
    print_pid = Queue.new
    results = Queue.new

    writer = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        TenantScope.with_company(company.id) do
          TimekeepingClockSubject.transaction do
            Organization.lock("FOR SHARE").find(organization.id)
            Company.lock("FOR SHARE").find(company.id)
            subject = TimekeepingClockSubject.create!(company: company, employee: employee, subject_kind: "employee")
            native_shift!(company: company, subject: subject, activation: activation, work_date: Date.new(2026, 11, 10))
            fence_held << true
            release_writer.pop(timeout: 10)
          end
        end
        results << [ :ok, :first_shift ]
      rescue StandardError => e
        results << [ :error, :first_shift, e ]
      end
    end
    print = nil
    begin
      Timeout.timeout(5) { fence_held.pop }
      print = print_thread(results, backend_pid: print_pid)
      # The print is shown waiting in the database, not just passing.
      wait_for_database_lock!(Timeout.timeout(5) { print_pid.pop })
      expect(print.join(0.2)).to be_nil
    ensure
      release_writer << true
      [ writer, print ].compact.each { |thread| Timeout.timeout(15) { thread.join } }
    end

    outcomes = 2.times.map { results.pop }
    expect(outcomes).to include([ :ok, :first_shift ])
    error = outcomes.find { |row| row.first == :error }&.last
    expect(error).to be_a(ArgumentError)
    expect(error.cause).to be_a(PayrollSourceFreshness::StaleError)
    expect(error.cause.code).to eq("payroll_source_unconfirmed")
    expect(CheckEvent.joins(:payroll_item).where(payroll_items: { pay_period_id: period.id }, event_type: "printed")).to be_empty
  end

  def wait_for_database_lock!(backend_pid)
    pid = Integer(backend_pid)
    Timeout.timeout(5) do
      loop do
        state = ActiveRecord::Base.connection.select_value("SELECT wait_event_type FROM pg_stat_activity WHERE pid = #{pid}")
        break if state == "Lock"

        sleep 0.01
      end
    end
  end

  # Removes only this example's rows, as payroll_source_freshness_concurrency_spec does.
  def cleanup!
    connection = ActiveRecord::Base.connection
    company_tables = connection.select_values(<<~SQL)
      SELECT table_name FROM information_schema.columns
      WHERE table_schema = current_schema() AND column_name = 'company_id'
        AND table_name NOT IN ('companies', 'users') AND table_name NOT LIKE 'pg_%'
    SQL
    item_ids = connection.select_values("SELECT id FROM payroll_items WHERE company_id = #{company.id}")
    item_tables = connection.select_values(<<~SQL)
      SELECT table_name FROM information_schema.columns
      WHERE table_schema = current_schema() AND column_name = 'payroll_item_id'
    SQL
    employee_tables = connection.select_values(<<~SQL)
      SELECT table_name FROM information_schema.columns
      WHERE table_schema = current_schema() AND column_name = 'employee_id' AND table_name <> 'employees'
    SQL
    employee_ids = connection.select_values("SELECT id FROM employees WHERE company_id = #{company.id}")
    user_ids = User.where(organization_id: organization.id).pluck(:id)
    TenantScope.as_system(reason: "Clean confirmation concurrency fixtures") do
      connection.transaction do
        connection.execute("SET LOCAL session_replication_role = 'replica'")
        item_tables.each { |table| connection.execute("DELETE FROM #{table} WHERE payroll_item_id IN (#{item_ids.join(',')})") } if item_ids.any?
        if employee_ids.any?
          employee_tables.each { |table| connection.execute("DELETE FROM #{table} WHERE employee_id IN (#{employee_ids.join(',')})") }
        end
        company_tables.each { |table| connection.execute("DELETE FROM #{table} WHERE company_id = #{company.id}") }
        connection.execute("DELETE FROM user_sessions WHERE user_id IN (#{user_ids.join(',')})") if user_ids.any?
        connection.execute("DELETE FROM users WHERE id IN (#{user_ids.join(',')})") if user_ids.any?
        connection.execute("DELETE FROM companies WHERE id = #{company.id}")
        connection.execute("DELETE FROM organizations WHERE id = #{organization.id}")
      end
    end
  end
end
