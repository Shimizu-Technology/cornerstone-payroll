# frozen_string_literal: true

require "rails_helper"
require Dir[Rails.root.join("db/migrate/*_create_certified_payroll_portal_mappings.rb")].fetch(0)

# Runs inside one transaction that is rolled back: PostgreSQL DDL is
# transactional, so the schema is untouched afterwards.
RSpec.describe CreateCertifiedPayrollPortalMappings, :ddl do
  self.use_transactional_tests = false

  let(:connection) { ApplicationRecord.connection }
  let(:migration) { described_class.new.tap { |m| m.verbose = false } }
  let(:table) { described_class::TABLE.to_s }

  def rolled_back
    ApplicationRecord.transaction do
      TenantScope.as_system(reason: "Migration spec") do
        connection.execute("SET LOCAL lock_timeout = '5s'")
        connection.execute("LOCK TABLE #{described_class::ROLLBACK_LOCK_ORDER.join(', ')} IN ACCESS EXCLUSIVE MODE")
        yield
      end
      raise ActiveRecord::Rollback
    end
  ensure
    DdlStatementCache.reset!
    CertifiedPayrollPortalMapping.reset_column_information
  end

  def table_exists?
    connection.select_value("SELECT to_regclass(#{connection.quote(table)}) IS NOT NULL")
  end

  it "rolls back cleanly and comes back with its table and company policy" do
    rolled_back do
      migration.down
      expect(table_exists?).to be(false)

      migration.up
      expect(table_exists?).to be(true)
      expect(connection.select_values("SELECT policyname FROM pg_policies WHERE schemaname = current_schema() AND tablename = #{connection.quote(table)}"))
        .to eq([ "company_isolation" ])
      expect(DatabaseIntegrity.verify!(connection)).to be(true)
    end
  end

  it "refuses to roll back once a mapping exists" do
    rolled_back do
      company = create(:company, demo: true)
      actor = create(:user, company: company)
      project = CertifiedPayrollProject.create!(company: company, code: "PROJ-A", name: "Project A", contractor_role: "prime", created_by: actor)
      CertifiedPayrollPortalMapping.create!(company: company, project: project, portal_type: "custom_csv", created_by: actor, updated_by: actor)

      expect { connection.transaction(requires_new: true) { migration.down } }
        .to raise_error(ActiveRecord::IrreversibleMigration, /portal mappings exist/)
    end
  end

  it "keeps personal details off unless the opt-in records who and when" do
    rolled_back do
      company = create(:company, demo: true)
      actor = create(:user, company: company)
      project = CertifiedPayrollProject.create!(company: company, code: "PROJ-A", name: "Project A", contractor_role: "prime", created_by: actor)
      mapping = CertifiedPayrollPortalMapping.create!(company: company, project: project, portal_type: "custom_csv", created_by: actor, updated_by: actor)
      expect(mapping.reload.include_pii).to be(false)
      expect(mapping.max_rows_per_file).to eq(200)
      expect { connection.transaction(requires_new: true) { mapping.update_columns(include_pii: true) } }
        .to raise_error(ActiveRecord::CheckViolation, /certified_portal_mappings_pii_check/)
      expect { connection.transaction(requires_new: true) { mapping.update_columns(max_rows_per_file: 0) } }
        .to raise_error(ActiveRecord::CheckViolation, /certified_portal_mappings_rows_check/)
    end
  end

  it "registers the table as directly company-protected (EXPECT_RLS EXPECTED_PAYROLL_RLS_TABLES)" do
    expect(RlsTables::RLS_PROTECTED_TABLES).to include(table)
    expect(RlsTables::PROTECTED_TABLES.size).to eq(EXPECTED_PAYROLL_RLS_TABLES)
  end
end
