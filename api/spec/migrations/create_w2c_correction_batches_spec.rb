# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261206010000_create_w2c_correction_batches")
require Rails.root.join("db/migrate/20261206010100_protect_w2c_retained_documents")

RSpec.describe "W-2c correction batch migrations", :ddl do
  self.use_transactional_tests = false

  let(:create_migration) { CreateW2cCorrectionBatches.new }
  let(:protect_migration) { ProtectW2cRetainedDocuments.new }
  let(:connection) { ApplicationRecord.connection }

  def run_transactional(migration, direction)
    ApplicationRecord.transaction do
      migration.suppress_messages { migration.public_send(direction) }
    end
  end

  def function_source(name)
    connection.select_value("SELECT prosrc FROM pg_proc WHERE proname = '#{name}' AND pronamespace = current_schema()::regnamespace")
  end

  after do
    run_transactional(create_migration, :up) unless connection.table_exists?(:w2c_correction_batches)
    run_transactional(protect_migration, :up)
    W2cCorrectionBatch.reset_column_information
    W2cCorrectionItem.reset_column_information
  end

  it "omits W-2c from DemoShapeMigrationFunctions by default while DatabaseIntegrity includes it" do
    expect(DemoShapeMigrationFunctions.schema_sql("public", include_agency_notices: true)).not_to include("w2c_correction_batches")
    included = DemoShapeMigrationFunctions.schema_sql("public", include_agency_notices: true, include_w2c: true)
    expect(included).to include("agency_notices", "w2c_correction_batches", "W-2c correction rows")
    expect(DatabaseIntegrity.snapshot_sql).to include("w2c_correction_batches")
  end

  it "rolls both migrations down and up cleanly, restoring the 20261205170100 guards in between" do
    run_transactional(protect_migration, :down)
    { "protect_retained_client_documents" => "agency_notice_events", "protect_hard_retained_client_documents_update" => "agency_notice_documents",
      "revert_demo_company_to_legacy_shape" => "agency_notices" }.each do |name, kept|
      expect(function_source(name)).to include(kept)
      expect(function_source(name)).not_to include("w2c_correction_batches")
    end

    run_transactional(create_migration, :down)
    expect(connection.table_exists?(:w2c_correction_batches)).to be(false)
    expect(connection.table_exists?(:w2c_correction_items)).to be(false)

    run_transactional(create_migration, :up)
    run_transactional(protect_migration, :up)
    expect(function_source("protect_retained_client_documents")).to include("w2c_correction_batches", "agency_notice_events", "payroll_filing_records")
    expect(function_source("revert_demo_company_to_legacy_shape")).to include("w2c_correction_batches", "agency_notices")
    expect(connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'w2c_correction_items'::regclass")).to eq(
      connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")
    )
    expect(DatabaseIntegrity.verify!).to be(true)
  end

  it "refuses both rollbacks once a correction batch exists, keeping the W-2c document guards" do
    company = nil
    TenantScope.as_system(reason: "Create W-2c migration rollback fixture") do
      company = create(:company)
      W2cCorrectionBatch.create!(company: company, tax_year: 2025, sequence_number: 1)
    end

    expect { run_transactional(protect_migration, :down) }.to raise_error(ActiveRecord::IrreversibleMigration, /must be kept/)
    expect(function_source("protect_retained_client_documents")).to include("w2c_correction_batches")
    expect(function_source("revert_demo_company_to_legacy_shape")).to include("w2c_correction_batches")

    expect { run_transactional(create_migration, :down) }.to raise_error(ActiveRecord::IrreversibleMigration, /must be kept/)
    expect(connection.table_exists?(:w2c_correction_batches)).to be(true)
  ensure
    if company
      TenantScope.as_system(reason: "Clean W-2c migration rollback fixture") do
        W2cCorrectionBatch.where(company_id: company.id).delete_all
        organization_id = company.organization_id
        AuditLog.where(organization_id: organization_id).delete_all
        Organization.where(id: organization_id).update_all(primary_company_id: nil)
        FinanceBook.where(organization_id: organization_id).delete_all
        Company.where(id: company.id).delete_all
        Organization.where(id: organization_id).delete_all
      end
    end
  end
end
