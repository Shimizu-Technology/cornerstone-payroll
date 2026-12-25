# frozen_string_literal: true

require "rails_helper"
require Dir[Rails.root.join("db/migrate/*_create_payroll_item_certified_lines.rb")].fetch(0)
require Dir[Rails.root.join("db/migrate/*_seed_prevailing_wage_cash_fringe_tax_rule.rb")].fetch(0)
require Dir[Rails.root.join("db/migrate/*_index_certified_payroll_columns.rb")].fetch(0)
require Dir[Rails.root.join("db/migrate/*_validate_certified_payroll_constraints.rb")].fetch(0)
require Dir[Rails.root.join("db/migrate/*_add_certified_payroll_retention_shared_guards.rb")].fetch(0)

# Runs inside one transaction that is rolled back: PostgreSQL DDL is
# transactional, so the schema is untouched afterwards. The spec isn't
# transactional itself, so every record it needs is created inside the
# rolled-back block.
RSpec.describe CreatePayrollItemCertifiedLines, :ddl do
  self.use_transactional_tests = false

  let(:connection) { ApplicationRecord.connection }
  let(:migration) { described_class.new.tap { |m| m.verbose = false } }
  let(:retention_shared) { AddCertifiedPayrollRetentionSharedGuards.new.tap { |m| m.verbose = false } }
  let(:seed) { SeedPrevailingWageCashFringeTaxRule.new.tap { |m| m.verbose = false } }
  let(:table) { described_class::TABLE.to_s }

  def rolled_back
    ApplicationRecord.transaction do
      TenantScope.as_system(reason: "Migration spec") { yield }
      raise ActiveRecord::Rollback
    end
  ensure
    DdlStatementCache.reset!
    [ PayrollItemCertifiedLine, PayrollItem, CertifiedPayrollTimeEntry ].each(&:reset_column_information)
  end

  def exists?(sql) = connection.select_value("SELECT #{sql} IS NOT NULL")

  it "rolls back cleanly and comes back with its table, columns, company policy, triggers and registered guards" do
    rolled_back do
      retention_shared.down
      migration.down
      expect(exists?("to_regclass('payroll_item_certified_lines')")).to be(false)
      expect(connection.column_exists?(:payroll_items, :certified_calculated_at)).to be(false)
      expect(connection.column_exists?(:certified_payroll_time_entries, :employee_wage_rate_id)).to be(false)
      expect(exists?("to_regproc('protect_certified_payroll_item_hours')")).to be(false)

      migration.up
      retention_shared.up
      expect(exists?("to_regclass('payroll_item_certified_lines')")).to be(true)
      expect(connection.select_values("SELECT policyname FROM pg_policies WHERE schemaname = current_schema() AND tablename = #{connection.quote(table)}"))
        .to eq([ "company_isolation" ])
      triggers = connection.select_values(<<~SQL)
        SELECT t.tgname FROM pg_trigger t JOIN pg_class c ON c.oid = t.tgrelid
        WHERE c.relname IN ('payroll_item_certified_lines', 'payroll_items', 'certified_payroll_wd_rates',
          'certified_payroll_wage_determinations', 'certified_payroll_project_regimes') AND NOT t.tgisinternal
      SQL
      expect(triggers).to include("payroll_item_certified_lines_derive_ids", "payroll_item_certified_lines_freeze",
        "payroll_item_certified_lines_no_truncate", "payroll_items_certified_hours", "certified_payroll_wd_rates_frozen",
        "certified_payroll_wage_determinations_frozen", "certified_payroll_project_regimes_frozen")
      expect(RlsTables::RLS_PROTECTED_TABLES).to include(table)
      expect(DatabaseIntegrity.verify!(connection)).to be(true)
    end
  end

  describe "lock-safe split on the existing tables (review round 1)" do
    let(:constraints) { %w[fk_payroll_items_certified_switch fk_certified_payroll_time_entries_wage_rate payroll_items_certified_marker_pair] }
    let(:indexes) { IndexCertifiedPayrollColumns::INDEXES.map { |_table, _columns, name, _predicate| name } }

    def validated = connection.select_rows("SELECT conname, convalidated FROM pg_constraint WHERE conname IN (#{constraints.map { |name| connection.quote(name) }.join(', ')})").to_h

    def valid_indexes
      connection.select_values(<<~SQL)
        SELECT c.relname FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid
        WHERE c.relname IN (#{indexes.map { |name| connection.quote(name) }.join(', ')}) AND i.indisvalid
      SQL
    end

    it "adds the constraints NOT VALID and no indexes on payroll_items or entries, then validates them separately" do
      rolled_back do
        migration.down
        migration.up
        expect(validated).to eq(constraints.index_with(false))
        expect(valid_indexes).to be_empty

        ValidateCertifiedPayrollConstraints.new.tap { |m| m.verbose = false }.up
        expect(validated).to eq(constraints.index_with(true))
      end
    end

    it "builds the indexes concurrently outside a transaction, under a 5s lock timeout it then restores, and keeps them on rollback" do
      expect(IndexCertifiedPayrollColumns.disable_ddl_transaction).to be(true)
      index_migration = IndexCertifiedPayrollColumns.new.tap { |m| m.verbose = false }
      statements = []
      subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") { |*, payload| statements << payload[:sql] }
      before = connection.select_value("SHOW lock_timeout")
      begin
        index_migration.down
        expect(valid_indexes).to match_array(indexes) # 20261214120000's rollback check still uses them.
        indexes.each { |name| connection.execute("DROP INDEX IF EXISTS #{connection.quote_table_name(name)}") }
        index_migration.up
      ensure
        ActiveSupport::Notifications.unsubscribe(subscriber)
        index_migration.up
      end
      expect(valid_indexes).to match_array(indexes)
      expect(statements.grep(/CREATE INDEX/)).to all(include("CONCURRENTLY"))
      expect(statements).to include("SET lock_timeout = '5s'")
      expect(connection.select_value("SHOW lock_timeout")).to eq(before)
    end

    # Runs the real rollback in a plain transaction, without the exclusive
    # pre-lock rolled_back takes for the other examples, and reads pg_locks from
    # a second connection as each retention check finishes (review rounds 2 and
    # 3, GPT): no check may run while an existing table is held ACCESS EXCLUSIVE.
    it "runs every retention check under SHARE, never under ACCESS EXCLUSIVE, then takes ACCESS EXCLUSIVE NOWAIT" do
      config = connection.pool.db_config.configuration_hash
      observer = PG.connect(host: config[:host], port: config[:port], dbname: config[:database], user: config[:username], password: config[:password])
      retention = %w[payroll_items certified_payroll_time_entries]
      locks_of = lambda do |pid|
        observer.exec_params(<<~SQL, [ pid ]).values.group_by(&:first).transform_values { |rows| rows.map(&:last).sort }
          SELECT c.relname, l.mode FROM pg_locks l JOIN pg_class c ON c.oid = l.relation
          WHERE l.pid = $1 AND l.granted AND c.relname IN ('payroll_items', 'certified_payroll_time_entries')
        SQL
      end
      at_checks = []
      after_down = nil
      begin
        attempts = 0
        begin
          attempts += 1
          ApplicationRecord.transaction do
            TenantScope.as_system(reason: "Migration spec") do
              pid = connection.select_value("SELECT pg_backend_pid()")
              # The tables the rollback never scans may be locked first, waiting out brief holders like autovacuum.
              connection.execute("SET LOCAL lock_timeout = '5s'")
              connection.execute("LOCK TABLE #{(described_class::ROLLBACK_LOCK_ORDER.map(&:to_s) - retention - [ table ]).join(', ')} IN ACCESS EXCLUSIVE MODE")
              subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
                at_checks << [ payload[:sql], locks_of.call(pid) ] if payload[:sql].start_with?("SELECT EXISTS")
              end
              begin
                migration.down
              ensure
                ActiveSupport::Notifications.unsubscribe(subscriber)
              end
              after_down = locks_of.call(pid)
            end
            raise ActiveRecord::Rollback
          end
        rescue ActiveRecord::LockWaitTimeout, ActiveRecord::StatementInvalid => error
          raise unless error.message.include?("could not obtain lock") && attempts < 3

          at_checks.clear
          retry
        end
      ensure
        observer.close
        DdlStatementCache.reset!
        [ PayrollItemCertifiedLine, PayrollItem, CertifiedPayrollTimeEntry ].each(&:reset_column_information)
      end

      expect(at_checks.map(&:first).join("\n")).to include("certified_calculated_switch_id IS NOT NULL", "employee_wage_rate_id IS NOT NULL")
      at_checks.each do |sql, locks|
        retention.each do |name|
          expect(locks.fetch(name, [])).to include("ShareLock"), sql
          expect(locks.fetch(name, [])).not_to include("AccessExclusiveLock"), sql
        end
      end
      retention.each { |name| expect(after_down.fetch(name)).to include("AccessExclusiveLock") }
    end
  end

  it "refuses to roll back once a paycheck is marked" do
    rolled_back do
      company = create(:company)
      actor = create(:user, company: company)
      employee = create(:employee, company: company)
      period = create(:pay_period, company: company, start_date: Date.new(2026, 6, 7), end_date: Date.new(2026, 6, 13), pay_date: Date.new(2026, 6, 19))
      switch = CompanyModuleSwitch.create!(company: company, key: ModuleSwitch::CERTIFIED_PAYROLL_KEY, turned_on_at: Time.current, turned_on_by: actor)
      create(:payroll_item, company: company, employee: employee, pay_period: period,
        certified_calculated_at: Time.current, certified_calculated_switch_id: switch.id)

      expect { connection.transaction(requires_new: true) { migration.down } }
        .to raise_error(ActiveRecord::IrreversibleMigration, /must be retained/)
    end
  end

  it "seeds one global cash fringe rule that is taxable for FIT, Social Security and Medicare, and removes it on rollback" do
    rolled_back do
      seed.down
      expect(PayComponentTaxRule.where(company_id: nil, component_key: "prevailing_wage_cash_fringe")).to be_empty
      seed.up
      seed.up # Idempotent.
      rule = PayComponentTaxRule.find_by!(company_id: nil, component_key: "prevailing_wage_cash_fringe")
      expect(rule).to have_attributes(fit_treatment: "taxable", social_security_treatment: "taxable", medicare_treatment: "taxable",
        additional_medicare_treatment: "taxable", swica_treatment: "included", retirement_treatment: "included",
        w2_gu_mapping: { "boxes" => %w[1 3 5] }, form_941_mapping: { "lines" => %w[2 5a 5c] }, effective_from: Date.new(2026, 1, 1))
      expect(rule).to be_valid
      expect(PayComponentTaxRule.where(company_id: nil, component_key: "prevailing_wage_cash_fringe").count).to eq(1)
    end
  end
end
