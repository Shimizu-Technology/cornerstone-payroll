# frozen_string_literal: true

require_relative "support/external_workforce_evidence_hold_guards"

# Legal and retention holds on retained workforce evidence (p5.01, #897).
# Additive only: one new table, empty at creation, behind no live code path.
#
# A hold covers the whole company, one snapshot, one worker (optionally
# within dates) or a range of work dates. While a hold is active (not
# released), retained evidence it covers cannot be cleared to expire. The
# evidence tables already refuse every DELETE and TRUNCATE; this table records
# who placed a hold, why, and who released it and why. A hold is never
# deleted, and only its release may be written after it is placed.
#
# The table carries company_id, composite tenant foreign keys to its snapshot
# and employee, and the standard company RLS policy (EXPECT_RLS 312 -> 313).
class CreateExternalWorkforceEvidenceHolds < ActiveRecord::Migration[8.1]
  TABLE = :external_workforce_evidence_holds

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    create_table TABLE do |t|
      t.bigint :company_id, null: false
      t.string :source_system, null: false, default: "aire"
      t.string :scope_kind, null: false
      t.bigint :snapshot_id
      t.bigint :employee_id
      t.date :covers_from
      t.date :covers_through
      t.text :reason, null: false
      t.bigint :placed_by_user_id, null: false
      t.datetime :placed_at, null: false
      t.datetime :released_at
      t.bigint :released_by_user_id
      t.text :release_reason
      t.timestamps

      t.index :company_id, where: "released_at IS NULL", name: :idx_ext_wf_evidence_holds_active
      t.index %i[company_id snapshot_id], where: "snapshot_id IS NOT NULL", name: :idx_ext_wf_evidence_holds_snapshot
      t.index %i[company_id employee_id], where: "employee_id IS NOT NULL", name: :idx_ext_wf_evidence_holds_employee
      t.index :placed_by_user_id, name: :idx_ext_wf_evidence_holds_placed_by
      t.index :released_by_user_id, where: "released_by_user_id IS NOT NULL", name: :idx_ext_wf_evidence_holds_released_by

      t.check_constraint "source_system IN ('aire')", name: :ext_wf_evidence_holds_source_check
      t.check_constraint "scope_kind IN ('company', 'snapshot', 'employee', 'date_range')", name: :ext_wf_evidence_holds_scope_check
      t.check_constraint <<~SQL.squish, name: :ext_wf_evidence_holds_scope_shape_check
        (scope_kind = 'company' AND snapshot_id IS NULL AND employee_id IS NULL AND covers_from IS NULL AND covers_through IS NULL)
        OR (scope_kind = 'snapshot' AND snapshot_id IS NOT NULL AND employee_id IS NULL AND covers_from IS NULL AND covers_through IS NULL)
        OR (scope_kind = 'employee' AND snapshot_id IS NULL AND employee_id IS NOT NULL
          AND (covers_from IS NULL) = (covers_through IS NULL))
        OR (scope_kind = 'date_range' AND snapshot_id IS NULL AND employee_id IS NULL
          AND covers_from IS NOT NULL AND covers_through IS NOT NULL)
      SQL
      t.check_constraint "covers_from IS NULL OR covers_through IS NULL OR covers_from <= covers_through",
        name: :ext_wf_evidence_holds_dates_check
      t.check_constraint "length(btrim(reason)) BETWEEN 10 AND 2000", name: :ext_wf_evidence_holds_reason_check
      t.check_constraint <<~SQL.squish, name: :ext_wf_evidence_holds_release_check
        (released_at IS NULL AND released_by_user_id IS NULL AND release_reason IS NULL)
        OR (released_at IS NOT NULL AND released_by_user_id IS NOT NULL AND release_reason IS NOT NULL
          AND length(btrim(release_reason)) BETWEEN 10 AND 2000 AND released_at >= placed_at)
      SQL
    end

    add_foreign_key TABLE, :companies, on_delete: :restrict
    add_foreign_key TABLE, :external_workforce_snapshots,
      column: %i[snapshot_id company_id source_system], primary_key: %i[id company_id source_system],
      name: :fk_ext_wf_evidence_holds_snapshot, on_delete: :restrict
    add_foreign_key TABLE, :employees, column: %i[employee_id company_id], primary_key: %i[id company_id],
      name: :fk_ext_wf_evidence_holds_employee, on_delete: :restrict
    add_foreign_key TABLE, :users, column: :placed_by_user_id, on_delete: :restrict
    add_foreign_key TABLE, :users, column: :released_by_user_id, on_delete: :restrict

    execute ExternalWorkforceEvidenceHoldGuards.schema_sql
    install_rls_policies(ExternalWorkforceEvidenceHoldGuards::TABLES)
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    ExternalWorkforceEvidenceHoldGuards.refuse_retained_evidence!(connection)

    # Dropping the table drops its triggers, constraints and RLS policies.
    drop_table TABLE
    ExternalWorkforceEvidenceHoldGuards::FUNCTIONS.each { |name| execute "DROP FUNCTION IF EXISTS #{name}()" }
  end

  private

  def install_rls_policies(tables)
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")
    tables.each do |table|
      execute "SELECT pg_temp.install_company_policy(current_schema(), '#{table}', NULL, NULL, false)"
      next unless enforced

      execute "ALTER TABLE #{table} ENABLE ROW LEVEL SECURITY"
      execute "ALTER TABLE #{table} FORCE ROW LEVEL SECURITY"
    end
  end
end
