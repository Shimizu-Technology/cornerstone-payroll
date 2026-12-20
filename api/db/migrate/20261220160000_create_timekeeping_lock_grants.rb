# frozen_string_literal: true

require_relative "support/timekeeping_lock_grant_guards"

# Per-person time-lock grants (W-D). Organization admins always hold time-lock
# rights; anyone else (a firm accountant, or a client manager) holds them for
# one company only while an unrevoked, unexpired row here says so.
# Additive: one new, empty company-scoped table under the standard company RLS
# policy (EXPECT_RLS 327 -> 328).
class CreateTimekeepingLockGrants < ActiveRecord::Migration[8.1]
  TABLE = TimekeepingLockGrantGuards::TABLE

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    create_table TABLE do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.references :user, null: false, foreign_key: { on_delete: :restrict }
      # Which side the person was on when granted. A login that later moves
      # between the firm and the client portal does not carry its grant over.
      t.string :grantee_kind, null: false
      t.text :grant_reason, null: false
      t.references :granted_by_user, null: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.datetime :granted_at, null: false
      t.datetime :expires_at
      t.references :revoked_by_user, foreign_key: { to_table: :users, on_delete: :restrict }
      t.datetime :revoked_at
      t.text :revocation_reason
      t.timestamps

      t.index %i[id company_id], unique: true, name: :idx_tk_lock_grants_tenant_key
      t.index %i[company_id user_id], unique: true, where: "revoked_at IS NULL",
        name: :idx_tk_lock_grants_one_open_per_user

      t.check_constraint "grantee_kind IN ('staff', 'client')", name: :tk_lock_grants_kind_check
      t.check_constraint "char_length(btrim(grant_reason)) BETWEEN 1 AND 500", name: :tk_lock_grants_reason_check
      t.check_constraint "expires_at IS NULL OR expires_at > granted_at", name: :tk_lock_grants_expiry_check
      t.check_constraint "user_id <> granted_by_user_id", name: :tk_lock_grants_not_self_check
      t.check_constraint <<~SQL.squish, name: :tk_lock_grants_lifecycle_check
        (revoked_at IS NULL AND revoked_by_user_id IS NULL AND revocation_reason IS NULL)
        OR (revoked_at IS NOT NULL AND revoked_by_user_id IS NOT NULL AND revocation_reason IS NOT NULL
          AND char_length(btrim(revocation_reason)) BETWEEN 1 AND 500)
      SQL
    end

    execute TimekeepingLockGrantGuards.schema_sql
    install_rls_policy
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE #{TABLE} IN ACCESS EXCLUSIVE MODE"
    if connection.select_value("SELECT EXISTS (SELECT 1 FROM #{TABLE})")
      raise ActiveRecord::IrreversibleMigration,
        "Time-lock grant history must be retained. Revoke grants and roll back the application code."
    end

    drop_table TABLE
    execute "DROP FUNCTION IF EXISTS protect_timekeeping_lock_grant_lifecycle()"
  end

  private

  def install_rls_policy
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")
    execute "SELECT pg_temp.install_company_policy(current_schema(), '#{TABLE}', NULL, NULL, false)"
    return unless enforced

    execute "ALTER TABLE #{TABLE} ENABLE ROW LEVEL SECURITY"
    execute "ALTER TABLE #{TABLE} FORCE ROW LEVEL SECURITY"
  end
end
