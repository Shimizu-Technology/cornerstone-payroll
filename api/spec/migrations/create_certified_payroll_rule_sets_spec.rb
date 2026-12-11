# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261212100100_create_certified_payroll_rule_sets")

# Runs inside one transaction that is rolled back: PostgreSQL DDL is
# transactional, so the schema is untouched afterwards.
RSpec.describe CreateCertifiedPayrollRuleSets, :ddl do
  self.use_transactional_tests = false

  let(:connection) { ApplicationRecord.connection }
  let(:migration) { described_class.new.tap { |m| m.verbose = false } }

  def rolled_back
    ApplicationRecord.transaction do
      TenantScope.as_system(reason: "Migration spec") { yield }
      raise ActiveRecord::Rollback
    end
  ensure
    DdlStatementCache.reset!
    CertifiedPayrollRuleSet.reset_column_information
  end

  def table?
    connection.select_value("SELECT to_regclass('certified_payroll_rule_sets') IS NOT NULL")
  end

  it "rolls back cleanly and comes back up with its guard and the four cited version 1 rows" do
    rolled_back do
      migration.down
      expect(table?).to be(false)

      migration.up
      CertifiedPayrollRuleSet.reset_column_information
      rows = CertifiedPayrollRuleSet.order(:regime_key)
      expect(rows.map { |row| [ row.regime_key, row.version, row.effective_from.iso8601, row.effective_to ] }).to eq([
        [ "federal_dbra", 1, "2026-01-01", nil ], [ "govguam_5gca_5801", 1, "2026-01-01", nil ],
        [ "govguam_ch55", 1, "2026-01-01", nil ], [ "guam_h2b_ccpwr", 1, "2026-01-01", nil ]
      ])
      expect(rows).to all(be_valid)
      expect(rows.to_h { |row| [ row.regime_key, row.params ] })
        .to eq(CertifiedPayrollRuleSetSeeds::ROWS.to_h { |row| [ row[:regime_key], row[:params] ] })
      expect(DatabaseIntegrity.verify!(connection)).to be(true)
    end
  end

  it "refuses to roll back once a later version exists" do
    rolled_back do
      migration.down
      migration.up
      CertifiedPayrollRuleSet.reset_column_information
      v1 = CertifiedPayrollRuleSet.find_by!(regime_key: "govguam_ch55")
      v1.update!(effective_to: Date.new(2026, 12, 31))
      CertifiedPayrollRuleSet.create!(v1.attributes.slice("regime_key", "params", "source_citations", "review_refs")
        .merge(version: 2, effective_from: Date.new(2027, 1, 1), approved_at: Time.current))

      expect { connection.transaction(requires_new: true) { migration.down } }
        .to raise_error(ActiveRecord::IrreversibleMigration, /beyond the seeded ones must be retained/)
    end
  end
end
