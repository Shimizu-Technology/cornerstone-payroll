# frozen_string_literal: true

require_relative "support/employee_tin_match_result_guards"

# IRS TIN Matching results recorded by staff (onboarding spec v5 §8.1, §10.3).
# A row never holds a taxpayer ID: only the TIN type, the keyed TIN
# fingerprint (W9TinFingerprint) and its key version, a keyed hash of the name
# that was checked, the result, and who recorded it, when and from which IRS
# source. The newest row for the worker's current name and TIN counts, so
# changing either one leaves the worker "not checked" again.
#
# Company-isolated like every tenant table (lib/rls_tables.rb): the standard
# company_isolation policy, enabled and forced when RLS is enforced. Append-only
# (EmployeeTinMatchResultGuards). Rolling back refuses while any result exists.
class CreateEmployeeTinMatchResults < ActiveRecord::Migration[8.1]
  TABLE = EmployeeTinMatchResultGuards::TABLE

  def up
    create_table :employee_tin_match_results do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :employee_id, null: false
      t.string :tin_type, null: false
      t.string :tin_fingerprint, null: false
      t.integer :tin_fingerprint_key_version, null: false
      t.string :name_hash, null: false
      t.string :result, null: false
      t.string :source, null: false
      t.date :checked_on, null: false
      t.references :recorded_by_user, null: false, index: { name: :idx_tin_match_results_recorder },
        foreign_key: { to_table: :users, on_delete: :restrict }
      t.datetime :created_at, null: false

      t.index %i[id company_id], unique: true, name: :idx_tin_match_results_tenant_key
      t.index %i[company_id employee_id created_at id], name: :idx_tin_match_results_employee

      t.check_constraint "tin_type IN ('ssn', 'itin', 'ein')", name: :tin_match_results_tin_type_check
      t.check_constraint "tin_fingerprint ~ '^[0-9a-f]{64}$'", name: :tin_match_results_fingerprint_check
      t.check_constraint "tin_fingerprint_key_version > 0", name: :tin_match_results_key_version_check
      t.check_constraint "name_hash ~ '^[0-9a-f]{64}$'", name: :tin_match_results_name_hash_check
      t.check_constraint "result IN ('match', 'mismatch')", name: :tin_match_results_result_check
      t.check_constraint "source IN ('irs_interactive', 'irs_bulk', 'irs_notice')", name: :tin_match_results_source_check
    end
    add_foreign_key :employee_tin_match_results, :employees, column: %i[employee_id company_id],
      primary_key: %i[id company_id], name: :fk_tin_match_results_employee, on_delete: :restrict

    execute EmployeeTinMatchResultGuards.schema_sql
    install_rls_policy
  end

  def down
    transaction do
      execute "SET LOCAL lock_timeout = '5s'"
      execute "SET LOCAL row_security = off"
      EmployeeTinMatchResultGuards.refuse_retained_results!(connection)
    end
    drop_table :employee_tin_match_results
    EmployeeTinMatchResultGuards::FUNCTIONS.each { |name| execute "DROP FUNCTION IF EXISTS #{name}() CASCADE" }
  end

  private

  def install_rls_policy
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    execute "SELECT pg_temp.install_company_policy(current_schema(), '#{TABLE}', NULL, NULL, false)"
    return unless connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")

    execute "ALTER TABLE #{TABLE} ENABLE ROW LEVEL SECURITY"
    execute "ALTER TABLE #{TABLE} FORCE ROW LEVEL SECURITY"
  end
end
