# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261212120000_create_legacy_tax_id_mappings")

# p4.02 (#994). Runs inside one transaction that is rolled back: PostgreSQL
# DDL is transactional, so the schema is untouched afterwards.
RSpec.describe CreateLegacyTaxIdMappings, :ddl do
  self.use_transactional_tests = false

  let(:connection) { ApplicationRecord.connection }
  let(:migration) { described_class.new.tap { |m| m.verbose = false } }
  let(:guard_functions) { %w[guard_tax_intake_submission_change guard_tax_return_document_change stamp_tax_return_workflow_event] }

  def rolled_back
    ApplicationRecord.transaction do
      yield
      raise ActiveRecord::Rollback
    end
  ensure
    DdlStatementCache.reset!
    [ LegacyTaxIdMapping, TaxClientContact, TaxDependent, TaxIntakeSubmission, TaxReturnDocument, TaxReturnIncomeSource,
      TaxReturnWorkflowEvent ].each(&:reset_column_information)
  end

  def guards_check_legacy_source_id?
    names = guard_functions.map { |name| connection.quote(name) }.join(", ")
    connection.select_values("SELECT prosrc FROM pg_proc WHERE proname IN (#{names})").all? { |body| body.include?("legacy_source_id") }
  end

  it "rolls back to the guards without legacy_source_id and comes back up with them" do
    rolled_back do
      migration.down
      expect(connection.table_exists?(:legacy_tax_id_mappings)).to be(false)
      expect(connection.column_exists?(:tax_return_documents, :legacy_source_id)).to be(false)
      expect(guards_check_legacy_source_id?).to be(false)

      migration.up
      expect(connection.table_exists?(:legacy_tax_id_mappings)).to be(true)
      expect(guards_check_legacy_source_id?).to be(true)
      expect(DatabaseIntegrity.verify!(connection)).to be(true)
    end
  end

  it "refuses to roll back while a migrated row exists" do
    # Every write, the organization included, rolls back with the transaction:
    # this group runs without transactional tests.
    rolled_back do
      organization = create(:organization)
      TenantScope.as_tax_system(reason: "Seed a crosswalk entry", actor: "spec") do
        LegacyTaxIdMapping.create!(organization: organization, entity_type: "tax_client", legacy_id: 1, native_id: 1)
      end
      expect { migration.down }.to raise_error(ActiveRecord::IrreversibleMigration, /Migrated legacy Tax rows exist/)
    end
  end

  it "fails closed instead of seeing no rows when row level security would filter the check" do
    # A throwaway role, created and dropped with the rolled-back transaction.
    role = "legacy_rollback_probe_#{SecureRandom.hex(4)}"
    rolled_back do
      connection.execute("CREATE ROLE #{role} NOLOGIN NOSUPERUSER NOBYPASSRLS")
      LegacyTaxIdMappingGuards::LEGACY_SOURCE_TABLES.each do |table|
        connection.execute("GRANT SELECT ON #{table} TO #{role}")
      end
      connection.execute("SET LOCAL ROLE #{role}")

      expect { migration.down }.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
    end
  end
end
