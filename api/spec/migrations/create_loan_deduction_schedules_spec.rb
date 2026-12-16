# frozen_string_literal: true

require "rails_helper"
require "timeout"
require Rails.root.join("db/migrate/20261208200000_create_loan_deduction_schedules")
require Rails.root.join("db/migrate/20261208200100_add_loan_deduction_schedules_module_switch_key")
require Rails.root.join("db/migrate/20261208200200_validate_loan_deduction_schedules_module_switch_key")

# Each example runs inside one transaction that is rolled back: PostgreSQL DDL
# is transactional, so the schema is untouched afterwards.
RSpec.describe CreateLoanDeductionSchedules, :ddl do
  self.use_transactional_tests = false

  let(:connection) { ApplicationRecord.connection }
  let(:create_tables) { described_class.new.tap { |migration| migration.verbose = false } }
  let(:add_key) { AddLoanDeductionSchedulesModuleSwitchKey.new.tap { |migration| migration.verbose = false } }
  let(:validate_key) { ValidateLoanDeductionSchedulesModuleSwitchKey.new.tap { |migration| migration.verbose = false } }

  # The rollback's LOCK TABLE ... NOWAIT fails at once on any lock another session holds, and in
  # the suite that can be autovacuum on a table earlier examples churned (payroll_items failed
  # this way in the merge queue). Taking the same locks first with a normal wait cancels a
  # blocking autovacuum and waits out anything else brief, so the migration's NOWAIT then finds
  # them already held. The NOWAIT examples leave out the table locked by their holder
  # session (`except:`).
  def rolled_back(except: nil)
    ApplicationRecord.transaction do
      TenantScope.as_system(reason: "Migration spec") do
        connection.execute("SET LOCAL lock_timeout = '30s'")
        tables = described_class::ROLLBACK_LOCK_ORDER.map(&:to_s) - [ except.to_s ]
        connection.execute("LOCK TABLE #{tables.join(', ')} IN ACCESS EXCLUSIVE MODE")
        yield
      end
      raise ActiveRecord::Rollback
    end
  ensure
    DdlStatementCache.reset!
    EmployeeLoan.reset_column_information
  end

  def table?(name)
    connection.select_value("SELECT to_regclass(#{connection.quote(name)}) IS NOT NULL")
  end

  def allowed_keys
    definition = connection.select_value(<<~SQL)
      SELECT pg_get_constraintdef(oid) FROM pg_constraint
      WHERE conrelid = 'company_module_switches'::regclass AND conname = 'company_module_switches_key_check'
    SQL
    definition.scan(/'([a-z_.]+)'/).flatten
  end

  # The three migrations run as db:rollback and db:migrate run them: newest
  # first on the way down, oldest first on the way up.
  it "rolls back cleanly when nothing uses it, and comes back up with its guards, RLS and key" do
    rolled_back do
      validate_key.down
      add_key.down
      expect(allowed_keys).not_to include(LoanSchedules::SCHEDULE_KEY)
      create_tables.down
      expect(described_class::TABLES.map { |table| table?(table.to_s) }).to all(be(false))
      expect(connection.column_exists?(:employee_loans, :deduction_schedule)).to be(false)
      expect(allowed_keys).not_to include(LoanSchedules::SCHEDULE_KEY)
      expect(allowed_keys).to include("payroll.firm_ops", "hr.checklists")

      create_tables.up
      add_key.up
      validate_key.up
      expect(allowed_keys).to include(LoanSchedules::SCHEDULE_KEY, "payroll.firm_ops")
      expect(described_class::TABLES.map { |table| table?(table.to_s) }).to all(be(true))
      expect(DatabaseIntegrity.verify!(connection)).to be(true)
      described_class::TABLES.each do |table|
        expect(RlsDatabase.table_status(connection).find { |row| row.fetch("table") == table.to_s }).to include("policy" => true)
      end
    end
  end

  it "refuses to roll back while a loan is on a schedule" do
    rolled_back do
      company = create(:company)
      employee = create(:employee, company: company)
      scheduled_loan!(employee)
      expect { create_tables.down }.to raise_error(ActiveRecord::IrreversibleMigration, /must be retained/)
      expect(table?("employee_loan_schedule_entries")).to be(true)
    end
  end

  # A write that commits between the checks and the drops would be dropped
  # with the tables, so the rollback locks out writers before its first check
  # and holds the locks through the drops. It locks the foreign key parents
  # too, parents first, so it never waits on a lock while holding another.
  it "locks every table it drops from, parents first, before checking, and keeps the locks" do
    locked = described_class::ROLLBACK_LOCK_ORDER.map(&:to_s)
    expect(locked.first(8)).to eq(%w[companies users company_module_switches company_pay_schedules pay_periods
      payroll_items employee_loans loan_transactions])
    statements = []
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") { |*, payload| statements << payload[:sql] }
    rolled_back do
      scheduled_loan!(create(:employee, company: create(:company)))
      expect { create_tables.down }.to raise_error(ActiveRecord::IrreversibleMigration)

      # The migration's own LOCK TABLE, not the one rolled_back takes first.
      lock = statements.index { |sql| sql.start_with?("LOCK TABLE") && sql.end_with?("NOWAIT") }
      expect(lock).to be < statements.index { |sql| sql.include?("SELECT EXISTS") }
      expect(statements[lock]).to eq("LOCK TABLE #{locked.join(', ')} IN ACCESS EXCLUSIVE MODE NOWAIT")
      held = connection.select_values(<<~SQL)
        SELECT c.relname FROM pg_locks l JOIN pg_class c ON c.oid = l.relation
        WHERE l.pid = pg_backend_pid() AND l.mode = 'AccessExclusiveLock' AND l.granted
      SQL
      expect(held).to include(*locked)
    end
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber)
  end

  # Taking no lock beyond those up front means the rollback never upgrades a
  # lock mid-way, which is what deadlocked live payroll transactions.
  it "takes no table lock after the up-front LOCK TABLE" do
    rolled_back do
      validate_key.down
      add_key.down
      create_tables.down
      held = connection.select_values(<<~SQL)
        SELECT DISTINCT c.relname FROM pg_locks l JOIN pg_class c ON c.oid = l.relation
        WHERE l.pid = pg_backend_pid() AND l.granted AND c.relkind IN ('r', 'p')
          AND l.mode IN ('ShareLock', 'ShareRowExclusiveLock', 'ExclusiveLock', 'AccessExclusiveLock')
          AND c.relnamespace = current_schema()::regnamespace
      SQL
      expect(held).to match_array(described_class::ROLLBACK_LOCK_ORDER.map(&:to_s) - described_class::TABLES.map(&:to_s))
    end
  end

  # Against live payroll traffic the rollback fails at once instead of
  # queueing behind (and deadlocking with) payroll transactions.
  [ "pay_periods", "companies", "loan_transactions" ].each do |table|
    it "fails at once with NOWAIT while another session holds a row lock on #{table}" do
      holding = Queue.new
      release = Queue.new
      holder = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do |other|
          other.transaction do
            other.execute("SELECT id FROM #{table} ORDER BY id LIMIT 1 FOR UPDATE")
            holding << other.select_value("SELECT pg_backend_pid()")
            release.pop
          end
        end
      rescue StandardError => error
        holding << error
      end
      pid = Timeout.timeout(10) { holding.pop }
      raise pid if pid.is_a?(Exception)

      expect(connection.select_value(<<~SQL)).to be(true)
        SELECT EXISTS (SELECT 1 FROM pg_locks WHERE pid = #{pid.to_i} AND relation = '#{table}'::regclass
          AND mode = 'RowShareLock' AND granted)
      SQL
      rolled_back(except: table) do
        lock_errors = described_class::ROLLBACK_LOCK_ORDER.map { |name| %(could not obtain lock on relation "#{name}") }
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        expect { create_tables.down }.to raise_error(ActiveRecord::LockWaitTimeout, Regexp.union(lock_errors)) do |error|
          expect(error.cause).to be_a(PG::LockNotAvailable)
        end
        # lock_timeout is 5s; NOWAIT doesn't wait for it.
        expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 2
      end
      expect(described_class::TABLES.map { |name| table?(name.to_s) }).to all(be(true))
    ensure
      release << true
      holder&.join(10)
    end
  end

  # The key migration is newer, so it rolls back, and refuses, before the
  # tables migration runs its own down.
  it "refuses to roll back the key while its activation history exists, before the tables roll back" do
    rolled_back do
      company = create(:company)
      schedule_activation!(company, create(:user, company: company))
      validate_key.down
      expect { add_key.down }.to raise_error(ActiveRecord::IrreversibleMigration, /history must be retained/)
      expect(allowed_keys).to include(LoanSchedules::SCHEDULE_KEY)
      expect(described_class::TABLES.map { |table| table?(table.to_s) }).to all(be(true))
    end
  end
end
