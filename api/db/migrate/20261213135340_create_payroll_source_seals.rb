# frozen_string_literal: true

require_relative "support/payroll_source_seal_guards"

# p2.10: staff and client approvals, commit and payment release bind to the
# payable revision and the native time evidence across the spanning workweek.
# A late time change is paid by one approved path, recorded as a disposition.
# The payroll that pays it can be linked later, as an append-only delivery.
class CreatePayrollSourceSeals < ActiveRecord::Migration[8.1]
  TABLES = %w[payroll_source_seals payroll_late_correction_dispositions payroll_late_correction_deliveries].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    add_index :payroll_review_packages, %i[id company_id pay_period_id], unique: true,
      name: :idx_payroll_review_packages_tenant_period_key

    create_table :payroll_source_seals do |t|
      t.references :company, null: false, foreign_key: { on_delete: :restrict }, index: false
      t.bigint :pay_period_id, null: false
      t.bigint :payroll_review_package_id
      t.string :stage, null: false
      t.string :payable_revision_digest, null: false
      t.string :source_digest, null: false
      t.string :native_manifest_digest
      t.datetime :source_watermark_at
      t.date :spanning_started_on, null: false
      t.date :spanning_ended_on, null: false
      t.date :material_ended_on, null: false
      t.jsonb :evidence, null: false, default: {}
      t.references :sealed_by, foreign_key: { to_table: :users, on_delete: :restrict }, index: true
      t.datetime :sealed_at, null: false
      t.datetime :created_at, null: false

      t.index %i[id company_id pay_period_id], unique: true, name: :idx_payroll_source_seals_tenant_period_key
      t.index %i[company_id pay_period_id stage id], name: :idx_payroll_source_seals_period_stage
      t.index :payroll_review_package_id, where: "payroll_review_package_id IS NOT NULL",
        name: :idx_payroll_source_seals_review_package

      t.check_constraint "stage IN ('staff_approval', 'client_approval', 'commit')", name: :payroll_source_seals_stage_check
      t.check_constraint "(stage = 'client_approval') = (payroll_review_package_id IS NOT NULL)",
        name: :payroll_source_seals_review_package_check
      t.check_constraint "payable_revision_digest ~ '^[0-9a-f]{64}$' AND source_digest ~ '^[0-9a-f]{64}$' AND " \
        "(native_manifest_digest IS NULL OR native_manifest_digest ~ '^[0-9a-f]{64}$')",
        name: :payroll_source_seals_digest_check
      t.check_constraint "spanning_started_on <= material_ended_on AND material_ended_on <= spanning_ended_on",
        name: :payroll_source_seals_range_check
      t.check_constraint "jsonb_typeof(evidence) = 'object'", name: :payroll_source_seals_evidence_check
    end

    add_foreign_key :payroll_source_seals, :pay_periods,
      column: %i[pay_period_id company_id], primary_key: %i[id company_id],
      name: :fk_payroll_source_seals_pay_period, on_delete: :restrict
    add_foreign_key :payroll_source_seals, :payroll_review_packages,
      column: %i[payroll_review_package_id company_id pay_period_id], primary_key: %i[id company_id pay_period_id],
      name: :fk_payroll_source_seals_review_package, on_delete: :restrict

    create_table :payroll_late_correction_dispositions do |t|
      t.references :company, null: false, foreign_key: { on_delete: :restrict }, index: false
      t.bigint :pay_period_id, null: false
      t.bigint :payroll_source_seal_id, null: false
      t.string :base_source_digest, null: false
      t.string :observed_source_digest, null: false
      t.datetime :observed_watermark_at
      t.string :paying_path, null: false
      t.date :deliver_by, null: false
      t.bigint :target_pay_period_id
      t.jsonb :changes_summary, null: false, default: []
      t.string :reason, null: false
      t.references :approved_by, null: false, foreign_key: { to_table: :users, on_delete: :restrict }, index: true
      t.datetime :approved_at, null: false
      t.datetime :created_at, null: false

      # One payer per change: a disposition chain never forks from the same base.
      t.index %i[payroll_source_seal_id base_source_digest], unique: true,
        name: :idx_payroll_late_corrections_single_payer
      t.index %i[company_id pay_period_id id], name: :idx_payroll_late_corrections_period
      t.index %i[id company_id pay_period_id], unique: true, name: :idx_payroll_late_corrections_tenant_period_key
      t.index :target_pay_period_id, where: "target_pay_period_id IS NOT NULL",
        name: :idx_payroll_late_corrections_target

      t.check_constraint "paying_path IN ('next_regular_payroll', 'corrective_paycheck')",
        name: :payroll_late_corrections_paying_path_check
      t.check_constraint "base_source_digest ~ '^[0-9a-f]{64}$' AND observed_source_digest ~ '^[0-9a-f]{64}$' AND " \
        "base_source_digest <> observed_source_digest",
        name: :payroll_late_corrections_digest_check
      t.check_constraint "char_length(btrim(reason)) BETWEEN 10 AND 1000", name: :payroll_late_corrections_reason_check
      t.check_constraint "jsonb_typeof(changes_summary) = 'array'", name: :payroll_late_corrections_summary_check
      t.check_constraint "target_pay_period_id IS NULL OR target_pay_period_id <> pay_period_id",
        name: :payroll_late_corrections_target_check
    end

    add_foreign_key :payroll_late_correction_dispositions, :payroll_source_seals,
      column: %i[payroll_source_seal_id company_id pay_period_id], primary_key: %i[id company_id pay_period_id],
      name: :fk_payroll_late_corrections_seal, on_delete: :restrict
    add_foreign_key :payroll_late_correction_dispositions, :pay_periods,
      column: %i[target_pay_period_id company_id], primary_key: %i[id company_id],
      name: :fk_payroll_late_corrections_target_period, on_delete: :restrict

    create_table :payroll_late_correction_deliveries do |t|
      t.references :company, null: false, foreign_key: { on_delete: :restrict }, index: false
      t.bigint :pay_period_id, null: false
      t.bigint :payroll_late_correction_disposition_id, null: false
      t.bigint :target_pay_period_id, null: false
      t.references :linked_by, null: false, foreign_key: { to_table: :users, on_delete: :restrict }, index: true
      t.datetime :linked_at, null: false
      t.datetime :created_at, null: false

      t.index %i[payroll_late_correction_disposition_id id], name: :idx_payroll_late_correction_deliveries_disposition
      t.index %i[company_id target_pay_period_id], name: :idx_payroll_late_correction_deliveries_target

      t.check_constraint "target_pay_period_id <> pay_period_id", name: :payroll_late_correction_deliveries_target_check
    end

    add_foreign_key :payroll_late_correction_deliveries, :payroll_late_correction_dispositions,
      column: %i[payroll_late_correction_disposition_id company_id pay_period_id], primary_key: %i[id company_id pay_period_id],
      name: :fk_payroll_late_correction_deliveries_disposition, on_delete: :restrict
    add_foreign_key :payroll_late_correction_deliveries, :pay_periods,
      column: %i[target_pay_period_id company_id], primary_key: %i[id company_id],
      name: :fk_payroll_late_correction_deliveries_target_period, on_delete: :restrict

    execute PayrollSourceSealGuards.schema_sql
    install_rls_policies
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE #{TABLES.join(', ')} IN ACCESS EXCLUSIVE MODE"
    if TABLES.any? { |table| connection.select_value("SELECT EXISTS (SELECT 1 FROM #{table})") }
      raise ActiveRecord::IrreversibleMigration,
        "Payroll approval source evidence must be retained. Roll back the application code and keep these tables."
    end

    drop_table :payroll_late_correction_deliveries
    drop_table :payroll_late_correction_dispositions
    drop_table :payroll_source_seals
    execute "DROP FUNCTION IF EXISTS prevent_payroll_source_seal_mutation()"
    remove_index :payroll_review_packages, name: :idx_payroll_review_packages_tenant_period_key
  end

  private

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
