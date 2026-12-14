# frozen_string_literal: true

require_relative "support/certified_payroll_guards"
require_relative "support/certified_payroll_rule_set_seeds"

# Certified payroll CP-0.2 (docs/certified-payroll/BUILD_PLAN.md): the global
# rule library of versioned statutory parameters per regime, seeded with
# version 1 of each regime from CertifiedPayrollRuleSetSeeds. Global reference
# data (RlsTables::RLS_GLOBAL_TABLES), so no company policy. One version per
# regime per date (exclusion constraint), append-only, and read-only for
# payroll_app (CertifiedPayrollGuards). Rolling back drops the library, so it refuses once
# any version beyond the seeded ones exists.
class CreateCertifiedPayrollRuleSets < ActiveRecord::Migration[8.1]
  REGIMES = CertifiedPayrollRuleSetSeeds::ROWS.map { |row| row.fetch(:regime_key) }.freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    create_table :certified_payroll_rule_sets do |t|
      t.string :regime_key, null: false, limit: 40
      t.integer :version, null: false
      t.date :effective_from, null: false
      t.date :effective_to
      t.jsonb :params, null: false
      t.jsonb :source_citations, null: false
      t.jsonb :review_refs, null: false, default: []
      t.references :approved_by, foreign_key: { to_table: :users, on_delete: :restrict }, index: false
      t.datetime :approved_at, null: false
      t.timestamps null: false

      t.index %i[regime_key version], unique: true, name: "idx_certified_payroll_rule_sets_regime_version"
      t.check_constraint "regime_key IN (#{REGIMES.map { |key| connection.quote(key) }.join(', ')})",
        name: "certified_payroll_rule_sets_regime_key_check"
      t.check_constraint "version > 0", name: "certified_payroll_rule_sets_version_positive"
      t.check_constraint "effective_to IS NULL OR effective_to >= effective_from", name: "certified_payroll_rule_sets_effective_range"
      t.check_constraint "jsonb_typeof(params) = 'object'", name: "certified_payroll_rule_sets_params_object"
      t.check_constraint "jsonb_typeof(source_citations) = 'object'", name: "certified_payroll_rule_sets_citations_object"
      t.check_constraint "jsonb_typeof(review_refs) = 'array'", name: "certified_payroll_rule_sets_review_refs_array"
      t.check_constraint "NOT (params ? 'minimum_wage')", name: "certified_payroll_rule_sets_no_minimum_wage"
      t.exclusion_constraint "regime_key WITH =, daterange(effective_from, effective_to, '[]') WITH &&",
        using: :gist, name: "certified_payroll_rule_sets_no_overlap"
    end

    execute CertifiedPayrollGuards.schema_sql(connection.select_value("SELECT current_schema()"))
    seed_rows
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "LOCK TABLE certified_payroll_rule_sets IN ACCESS EXCLUSIVE MODE"
    if connection.select_value("SELECT EXISTS (SELECT 1 FROM certified_payroll_rule_sets WHERE version > 1)")
      raise ActiveRecord::IrreversibleMigration,
        "Certified payroll rule set versions beyond the seeded ones must be retained."
    end

    drop_table :certified_payroll_rule_sets
    execute CertifiedPayrollGuards.drop_sql
  end

  private

  def seed_rows
    CertifiedPayrollRuleSetSeeds::ROWS.each do |row|
      execute <<~SQL
        INSERT INTO certified_payroll_rule_sets
          (regime_key, version, effective_from, params, source_citations, review_refs, approved_at, created_at, updated_at)
        VALUES (
          #{connection.quote(row.fetch(:regime_key))}, #{Integer(row.fetch(:version))},
          #{connection.quote(row.fetch(:effective_from))}::date,
          #{connection.quote(row.fetch(:params).to_json)}::jsonb,
          #{connection.quote(row.fetch(:source_citations).to_json)}::jsonb,
          #{connection.quote(row.fetch(:review_refs).to_json)}::jsonb,
          CURRENT_TIMESTAMP, CURRENT_TIMESTAMP, CURRENT_TIMESTAMP
        )
      SQL
    end
  end
end
