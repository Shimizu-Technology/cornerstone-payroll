# frozen_string_literal: true

require_relative "support/timekeeping_time_only_guards"

# Time-only contributors (p2.01): an explicit firm grant lets a login submit
# time for costing in one company without an employee record, pay or stubs.
class CreateTimekeepingTimeOnlyTables < ActiveRecord::Migration[8.1]
  TABLES = %w[timekeeping_time_only_grants timekeeping_time_only_entries].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    create_grants
    create_entries
    execute TimekeepingTimeOnlyGuards.schema_sql
    install_rls_policies
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE #{TABLES.reverse.join(', ')} IN ACCESS EXCLUSIVE MODE"
    if TABLES.any? { |table| connection.select_value("SELECT EXISTS (SELECT 1 FROM #{table})") }
      raise ActiveRecord::IrreversibleMigration, "Time-only grants and entries must be retained. Revoke grants and roll back application code."
    end

    drop_table :timekeeping_time_only_entries
    drop_table :timekeeping_time_only_grants
    execute "DROP FUNCTION IF EXISTS protect_timekeeping_time_only_entries()"
    execute "DROP FUNCTION IF EXISTS protect_timekeeping_time_only_grant_lifecycle()"
  end

  private

  def create_grants
    create_table :timekeeping_time_only_grants do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.references :user, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.string :status, null: false, default: "active"
      t.text :grant_reason, null: false
      t.references :granted_by_user, null: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.datetime :granted_at, null: false
      t.references :revoked_by_user, foreign_key: { to_table: :users, on_delete: :restrict }
      t.datetime :revoked_at
      t.text :revocation_reason
      t.timestamps

      # Entries reference (id, company_id, user_id), so an entry can only name
      # its own company's grant and that grant's own login.
      t.index %i[id company_id user_id], unique: true, name: :idx_tk_time_only_grants_tenant_key
      t.index %i[company_id user_id], unique: true, where: "status = 'active'",
        name: :idx_tk_time_only_grants_one_active_per_user
      t.index %i[user_id status], name: :idx_tk_time_only_grants_user_status

      t.check_constraint "status IN ('active', 'revoked')", name: :tk_time_only_grants_status_check
      t.check_constraint "char_length(btrim(grant_reason)) BETWEEN 1 AND 500", name: :tk_time_only_grants_reason_check
      t.check_constraint <<~SQL.squish, name: :tk_time_only_grants_lifecycle_check
        (
          status = 'active'
          AND revoked_at IS NULL
          AND revoked_by_user_id IS NULL
          AND revocation_reason IS NULL
        ) OR (
          status = 'revoked'
          AND revoked_at IS NOT NULL
          AND revoked_by_user_id IS NOT NULL
          AND revocation_reason IS NOT NULL
          AND char_length(btrim(revocation_reason)) BETWEEN 1 AND 500
        )
      SQL
    end
  end

  def create_entries
    create_table :timekeeping_time_only_entries do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :grant_id, null: false
      t.references :user, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.date :work_date, null: false
      t.integer :minutes, null: false
      t.text :description, null: false
      t.string :action_key, null: false
      t.string :request_fingerprint, null: false
      t.datetime :submitted_at, null: false
      t.timestamps

      t.index %i[company_id user_id action_key], unique: true, name: :idx_tk_time_only_entries_scoped_key
      t.index %i[company_id grant_id work_date], name: :idx_tk_time_only_entries_grant_date
      t.index %i[grant_id company_id user_id], name: :idx_tk_time_only_entries_grant

      t.check_constraint "minutes BETWEEN 1 AND 1440", name: :tk_time_only_entries_minutes_check
      t.check_constraint "char_length(btrim(description)) BETWEEN 1 AND 500", name: :tk_time_only_entries_description_check
      t.check_constraint "action_key ~ '^[A-Za-z0-9._:-]{1,128}$'", name: :tk_time_only_entries_action_key_check
      t.check_constraint "request_fingerprint ~ '^[0-9a-f]{64}$'", name: :tk_time_only_entries_fingerprint_check
    end

    add_foreign_key :timekeeping_time_only_entries, :timekeeping_time_only_grants,
      column: %i[grant_id company_id user_id], primary_key: %i[id company_id user_id],
      name: :fk_tk_time_only_entries_grant, on_delete: :restrict
  end

  def install_rls_policies
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    rls_enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")

    TABLES.each do |table_name|
      execute "SELECT pg_temp.install_company_policy(current_schema(), '#{table_name}', NULL, NULL, false)"
      next unless rls_enforced

      execute "ALTER TABLE #{table_name} ENABLE ROW LEVEL SECURITY"
      execute "ALTER TABLE #{table_name} FORCE ROW LEVEL SECURITY"
    end
  end
end
