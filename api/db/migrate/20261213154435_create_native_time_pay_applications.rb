# frozen_string_literal: true

require_relative "support/native_time_pay_guards"

# p2.11: a company with an authorized, dated Payroll time ownership can apply
# reviewed native time to a payable run. The authorization is the dated
# ownership record; each apply keeps append-only evidence of the exact native
# day revisions and manifest it wrote. Payroll time allocations point at the
# exact native DailyTimeRecord revision each paid day came from; a trigger
# refuses a native allocation on any item that does not hold applied Payroll time
# for the same company and worker, and refuses to move an item off Payroll time
# while native allocations still back it. A second trigger keeps authorizations
# to demo companies.
class CreateNativeTimePayApplications < ActiveRecord::Migration[8.1]
  TABLES = %w[native_time_pay_applications native_time_pay_authorizations].freeze
  ALLOCATION_LEDGERS = %w[authoritative parallel test historical].freeze
  ALLOCATION_SOURCES = %w[schedule import manual correction_reference production_backfill].freeze
  ITEM_TIMEKEEPING_SOURCES = %w[schedule import manual correction_reference production_backfill].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    create_table :native_time_pay_authorizations do |t|
      t.references :company, null: false, foreign_key: { on_delete: :restrict }, index: false
      t.date :starts_on, null: false
      t.date :ends_on
      t.string :reason, null: false
      t.references :authorized_by, null: false, foreign_key: { to_table: :users, on_delete: :restrict }, index: true
      t.datetime :authorized_at, null: false
      t.datetime :revoked_at
      t.references :revoked_by, foreign_key: { to_table: :users, on_delete: :restrict }, index: true
      t.string :revoke_reason
      t.datetime :created_at, null: false

      t.index %i[id company_id], unique: true, name: :idx_native_time_pay_authorizations_tenant_key
      t.index %i[company_id starts_on], name: :idx_native_time_pay_authorizations_company_dates

      t.check_constraint "ends_on IS NULL OR ends_on >= starts_on", name: :native_time_pay_authorizations_dates_check
      t.check_constraint "char_length(btrim(reason)) BETWEEN 10 AND 1000", name: :native_time_pay_authorizations_reason_check
      t.check_constraint "(revoked_at IS NULL AND revoked_by_id IS NULL AND revoke_reason IS NULL) OR " \
        "(revoked_at IS NOT NULL AND revoked_by_id IS NOT NULL AND char_length(btrim(revoke_reason)) BETWEEN 10 AND 1000)",
        name: :native_time_pay_authorizations_revoke_check
    end
    # One active dated owner per company and day.
    execute <<~SQL
      ALTER TABLE native_time_pay_authorizations
        ADD CONSTRAINT native_time_pay_authorizations_no_overlap
        EXCLUDE USING gist (company_id WITH =, daterange(starts_on, ends_on, '[]') WITH &&)
        WHERE (revoked_at IS NULL)
    SQL

    create_table :native_time_pay_applications do |t|
      t.references :company, null: false, foreign_key: { on_delete: :restrict }, index: false
      t.bigint :pay_period_id, null: false
      t.bigint :native_time_pay_authorization_id, null: false
      t.string :idempotency_key, null: false
      t.string :request_fingerprint, null: false
      t.string :manifest_digest, null: false
      t.string :source_digest, null: false
      t.string :payable_revision_digest, null: false
      t.integer :employee_count, null: false
      t.integer :day_count, null: false
      t.jsonb :evidence, null: false, default: {}
      t.references :applied_by, null: false, foreign_key: { to_table: :users, on_delete: :restrict }, index: true
      t.datetime :applied_at, null: false
      t.datetime :created_at, null: false

      # A repeated request replays this row instead of applying twice.
      t.index %i[pay_period_id idempotency_key], unique: true, name: :idx_native_time_pay_applications_idempotency
      t.index %i[company_id pay_period_id id], name: :idx_native_time_pay_applications_period
      t.index :native_time_pay_authorization_id, name: :idx_native_time_pay_applications_authorization

      t.check_constraint "char_length(idempotency_key) BETWEEN 8 AND 128", name: :native_time_pay_applications_key_check
      t.check_constraint "request_fingerprint ~ '^[0-9a-f]{64}$' AND manifest_digest ~ '^[0-9a-f]{64}$' AND " \
        "source_digest ~ '^[0-9a-f]{64}$' AND payable_revision_digest ~ '^[0-9a-f]{64}$'",
        name: :native_time_pay_applications_digest_check
      t.check_constraint "employee_count >= 0 AND day_count >= 0", name: :native_time_pay_applications_count_check
      t.check_constraint "jsonb_typeof(evidence) = 'object'", name: :native_time_pay_applications_evidence_check
    end

    add_foreign_key :native_time_pay_applications, :pay_periods,
      column: %i[pay_period_id company_id], primary_key: %i[id company_id],
      name: :fk_native_time_pay_applications_pay_period, on_delete: :restrict
    add_foreign_key :native_time_pay_applications, :native_time_pay_authorizations,
      column: %i[native_time_pay_authorization_id company_id], primary_key: %i[id company_id],
      name: :fk_native_time_pay_applications_authorization, on_delete: :restrict

    replace_check :payroll_time_allocations, :payroll_time_allocations_ledger_check,
      "ledger_key IN (#{quoted(ALLOCATION_LEDGERS + [ 'native_clock' ])})"
    replace_check :payroll_time_allocations, :payroll_time_allocations_source_check,
      "source IN (#{quoted(ALLOCATION_SOURCES + [ 'native_clock' ])})"
    execute <<~SQL
      ALTER TABLE payroll_time_allocations
        ADD CONSTRAINT payroll_time_allocations_native_clock_pair_check
        CHECK ((ledger_key = 'native_clock') = (source = 'native_clock')) NOT VALID
    SQL
    execute "ALTER TABLE payroll_time_allocations VALIDATE CONSTRAINT payroll_time_allocations_native_clock_pair_check"
    replace_check :payroll_items, :payroll_items_timekeeping_source_check,
      "timekeeping_source IS NULL OR timekeeping_source IN (#{quoted(ITEM_TIMEKEEPING_SOURCES + [ 'native_time' ])})"

    execute NativeTimePayGuards.schema_sql
    install_rls_policies
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE #{TABLES.join(', ')}, payroll_time_allocations, payroll_items IN ACCESS EXCLUSIVE MODE"
    retained = TABLES.any? { |table| connection.select_value("SELECT EXISTS (SELECT 1 FROM #{table})") } ||
      connection.select_value("SELECT EXISTS (SELECT 1 FROM payroll_time_allocations WHERE ledger_key = 'native_clock')") ||
      connection.select_value("SELECT EXISTS (SELECT 1 FROM payroll_items WHERE timekeeping_source = 'native_time')")
    if retained
      raise ActiveRecord::IrreversibleMigration,
        "Payroll time pay evidence must be retained. Roll back the application code and keep these tables."
    end

    execute "DROP TRIGGER IF EXISTS payroll_time_allocations_native_clock_guard ON payroll_time_allocations"
    execute "DROP FUNCTION IF EXISTS guard_native_clock_payroll_time_allocation()"
    execute "DROP TRIGGER IF EXISTS payroll_items_keep_native_payroll_time ON payroll_items"
    execute "DROP FUNCTION IF EXISTS guard_payroll_item_keeps_native_payroll_time()"
    replace_check :payroll_items, :payroll_items_timekeeping_source_check,
      "timekeeping_source IS NULL OR timekeeping_source IN (#{quoted(ITEM_TIMEKEEPING_SOURCES)})"
    execute "ALTER TABLE payroll_time_allocations DROP CONSTRAINT payroll_time_allocations_native_clock_pair_check"
    replace_check :payroll_time_allocations, :payroll_time_allocations_source_check,
      "source IN (#{quoted(ALLOCATION_SOURCES)})"
    replace_check :payroll_time_allocations, :payroll_time_allocations_ledger_check,
      "ledger_key IN (#{quoted(ALLOCATION_LEDGERS)})"

    drop_table :native_time_pay_applications
    drop_table :native_time_pay_authorizations
    execute "DROP FUNCTION IF EXISTS prevent_native_time_pay_application_mutation()"
    execute "DROP FUNCTION IF EXISTS guard_native_time_pay_authorization_change()"
    execute "DROP FUNCTION IF EXISTS guard_native_time_pay_authorization_insert()"
  end

  private

  def quoted(values)
    values.map { |value| connection.quote(value) }.join(", ")
  end

  # Widening or narrowing a value list: add NOT VALID, then validate, so the
  # table is scanned once without rewriting it.
  def replace_check(table, name, expression)
    execute <<~SQL
      ALTER TABLE #{table}
        DROP CONSTRAINT #{name},
        ADD CONSTRAINT #{name} CHECK (#{expression}) NOT VALID
    SQL
    execute "ALTER TABLE #{table} VALIDATE CONSTRAINT #{name}"
  end

  def install_rls_policies
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    rls_enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'pay_periods'::regclass")

    TABLES.each do |table_name|
      execute "SELECT pg_temp.install_company_policy(current_schema(), '#{table_name}', NULL, NULL, false)"
      next unless rls_enforced

      execute "ALTER TABLE #{table_name} ENABLE ROW LEVEL SECURITY"
      execute "ALTER TABLE #{table_name} FORCE ROW LEVEL SECURITY"
    end
  end
end
