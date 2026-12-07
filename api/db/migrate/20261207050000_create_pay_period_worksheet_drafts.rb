# frozen_string_literal: true

# B-06: one autosaved, conflict-checked hours worksheet draft per uncommitted
# pay run, plus a monotonic revision on the run itself. The revision bumps on
# every authoritative worksheet change (calculate, import, refresh, approve,
# unapprove, item edit, commit, void), so a late autosave from a stale tab can
# never recreate a draft that was calculated or discarded.
class CreatePayPeriodWorksheetDrafts < ActiveRecord::Migration[8.1]
  TABLE = "pay_period_worksheet_drafts"

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    add_column :pay_periods, :worksheet_revision, :integer, null: false, default: 0

    create_table TABLE do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :pay_period_id, null: false
      t.jsonb :payload, null: false, default: {}
      t.integer :lock_version, null: false, default: 0
      t.references :updated_by, foreign_key: { to_table: :users, on_delete: :nullify }
      t.string :base_calculation_fingerprint
      t.timestamps null: false

      t.check_constraint "jsonb_typeof(payload) = 'object'", name: "pay_period_worksheet_drafts_payload_object"
      t.check_constraint "lock_version >= 0", name: "pay_period_worksheet_drafts_lock_version_check"
    end

    add_index TABLE, :pay_period_id, unique: true, name: "idx_pay_period_worksheet_drafts_pay_period"
    add_index TABLE, :company_id, name: "idx_pay_period_worksheet_drafts_company"
    # Tenant FK: a draft can only point at a run in its own company, and goes
    # with the run when an uncommitted run is deleted.
    add_foreign_key TABLE, :pay_periods, column: %i[pay_period_id company_id], primary_key: %i[id company_id],
      name: "fk_pay_period_worksheet_drafts_pay_period_tenant", on_delete: :cascade

    install_rls_policies
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    drop_table TABLE
    remove_column :pay_periods, :worksheet_revision
  end

  private

  # The same company policy RlsDatabase.install! creates.
  def install_rls_policies
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    execute "SELECT pg_temp.install_company_policy(current_schema(), '#{TABLE}', NULL, NULL, false, NULL, false)"
    rls_enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'employee_account_links'::regclass")
    return unless rls_enforced

    execute "ALTER TABLE #{TABLE} ENABLE ROW LEVEL SECURITY"
    execute "ALTER TABLE #{TABLE} FORCE ROW LEVEL SECURITY"
  end
end
