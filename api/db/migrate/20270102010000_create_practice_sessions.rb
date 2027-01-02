# frozen_string_literal: true

# "Practice as" (p2.100): a super admin works as one person at a practice
# (demo) company, without that person's sign-in. Separate from view_as_grants,
# which stay view only.
#
# audit_logs.practice_session_id names the session on every activity entry made
# in one. Like view_as_grant_id it has no foreign key, so the entry keeps it
# after the session's row is gone.
#
# One new table under the standard company RLS policy.
class CreatePracticeSessions < ActiveRecord::Migration[8.1]
  def up
    execute "SET LOCAL lock_timeout = '5s'"

    create_table :practice_sessions do |t|
      t.references :company, null: false, foreign_key: { on_delete: :cascade }
      t.bigint :staff_user_id, null: false
      t.bigint :target_user_id
      t.bigint :target_employee_id
      t.string :token_digest, null: false, index: { unique: true }
      t.datetime :expires_at, null: false
      t.datetime :ended_at
      t.timestamps null: false

      t.check_constraint "num_nonnulls(target_user_id, target_employee_id) = 1", name: "practice_sessions_one_target"
      t.check_constraint "token_digest ~ '^[0-9a-f]{64}$'", name: "practice_sessions_token_digest"
      t.check_constraint "expires_at > created_at AND expires_at <= created_at + interval '8 hours'",
        name: "practice_sessions_max_lifetime"
    end

    add_column :audit_logs, :practice_session_id, :bigint

    execute File.read(Rails.root.join("db/rls_policies.sql"))
    execute "SELECT pg_temp.install_company_policy(current_schema(), 'practice_sessions', NULL, NULL, false)"
    return unless connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'view_as_grants'::regclass")

    execute "ALTER TABLE practice_sessions ENABLE ROW LEVEL SECURITY"
    execute "ALTER TABLE practice_sessions FORCE ROW LEVEL SECURITY"
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    remove_column :audit_logs, :practice_session_id
    drop_table :practice_sessions
  end
end
