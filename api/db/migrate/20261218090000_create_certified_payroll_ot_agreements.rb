# frozen_string_literal: true

# Certified payroll CP-1.3b (docs/certified-payroll/BUILD_PLAN.md CP-1.3b,
# SPEC.md §4.1 item 1, §5.2 step 2): a recorded advance agreement with one
# employee to pay overtime at the rate in effect (29 U.S.C. § 207(g)(2)).
# Overtime is computed per employee per workweek; a workweek uses the rate in
# effect only when one of these rows covers the whole week, otherwise the
# weighted average (29 CFR 778.115). The agreement must be made before the
# work it covers, so agreed_on can't be later than effective_on.
#
# Additive only: one new, empty, company-scoped table under the standard
# company RLS policy (EXPECT_RLS 316 -> 317). Nothing reads it unless the
# demo-only payroll.certified_payroll switch is open. Rolling back is refused
# once a row exists, because frozen certified lines name the agreement in
# their trace.
class CreateCertifiedPayrollOtAgreements < ActiveRecord::Migration[8.1]
  TABLE = :certified_payroll_ot_agreements
  ROLLBACK_LOCK_ORDER = %i[companies users employees certified_payroll_ot_agreements].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    create_table TABLE do |t|
      t.bigint :company_id, null: false
      t.bigint :employee_id, null: false
      t.date :agreed_on, null: false
      t.date :effective_on, null: false
      t.date :ends_on
      # Private storage key of the signed agreement.
      t.string :document_storage_key, null: false, limit: 500
      t.text :note
      t.bigint :recorded_by_user_id, null: false
      t.timestamps null: false

      t.index %i[id company_id], unique: true, name: "idx_certified_payroll_ot_agreements_tenant_key"
      t.index %i[company_id employee_id effective_on], name: "idx_certified_payroll_ot_agreements_employee_dates"
      t.index %i[employee_id company_id], name: "idx_certified_payroll_ot_agreements_employee"
      t.index :recorded_by_user_id, name: "idx_certified_payroll_ot_agreements_recorded_by"

      t.check_constraint "ends_on IS NULL OR ends_on >= effective_on", name: "certified_payroll_ot_agreements_dates_check"
      t.check_constraint "agreed_on <= effective_on", name: "certified_payroll_ot_agreements_advance_check"
      t.check_constraint "btrim(document_storage_key) <> ''", name: "certified_payroll_ot_agreements_document_check"
    end

    add_foreign_key TABLE, :companies, on_delete: :restrict
    add_foreign_key TABLE, :employees, column: %i[employee_id company_id], primary_key: %i[id company_id],
      name: "fk_certified_payroll_ot_agreements_employee", on_delete: :restrict
    add_foreign_key TABLE, :users, column: :recorded_by_user_id, name: "fk_certified_payroll_ot_agreements_recorded_by",
      on_delete: :restrict

    install_rls_policies
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE #{ROLLBACK_LOCK_ORDER.join(', ')} IN ACCESS EXCLUSIVE MODE NOWAIT"
    if connection.select_value("SELECT EXISTS (SELECT 1 FROM #{TABLE})")
      raise ActiveRecord::IrreversibleMigration,
        "Certified overtime agreements must be retained. Roll back the application code instead."
    end

    drop_table TABLE
  end

  private

  def install_rls_policies
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")
    execute "SELECT pg_temp.install_company_policy(current_schema(), '#{TABLE}', NULL, NULL, false)"
    return unless enforced

    execute "ALTER TABLE #{TABLE} ENABLE ROW LEVEL SECURITY"
    execute "ALTER TABLE #{TABLE} FORCE ROW LEVEL SECURITY"
  end
end
