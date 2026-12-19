# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261206030000_create_w2c_correction_batches")
require Rails.root.join("db/migrate/20261206030100_protect_w2c_retained_documents")
require Rails.root.join("db/migrate/20261206120000_add_amendment_links_to_agency_notices")
require Rails.root.join("db/migrate/20261206180000_add_form_941x_w2c_composite_fk")
require Rails.root.join("db/migrate/20261207060100_protect_fulfillment_step_proof_documents")

RSpec.describe "W-2c correction batch migrations", :ddl do
  self.use_transactional_tests = false

  let(:create_migration) { CreateW2cCorrectionBatches.new }
  let(:protect_migration) { ProtectW2cRetainedDocuments.new }
  let(:amendment_links_migration) { AddAmendmentLinksToAgencyNotices.new }
  let(:form_941x_w2c_fk_migration) { AddForm941xW2cCompositeFk.new }
  let(:fulfillment_protect_migration) { ProtectFulfillmentStepProofDocuments.new }
  let(:connection) { ApplicationRecord.connection }

  # Records each migration's version like the migrator does, so the
  # 20261206030000 rollback order guard sees what is applied.
  def run_transactional(migration, direction)
    ApplicationRecord.transaction do
      migration.suppress_messages { migration.public_send(direction) }
      version = case migration
      when ProtectW2cRetainedDocuments then "20261206030100"
      when AddAmendmentLinksToAgencyNotices then "20261206120000"
      when AddForm941xW2cCompositeFk then "20261206180000"
      when ProtectFulfillmentStepProofDocuments then "20261207060100"
      else "20261206030000"
      end
      if direction == :down
        connection.execute("DELETE FROM schema_migrations WHERE version = '#{version}'")
      else
        connection.execute("INSERT INTO schema_migrations (version) VALUES ('#{version}') ON CONFLICT DO NOTHING")
      end
    end
  end

  def function_source(name)
    connection.select_value("SELECT prosrc FROM pg_proc WHERE proname = '#{name}' AND pronamespace = current_schema()::regnamespace")
  end

  after do
    run_transactional(create_migration, :up) unless connection.table_exists?(:w2c_correction_batches)
    run_transactional(protect_migration, :up)
    run_transactional(fulfillment_protect_migration, :up) if connection.table_exists?(:pay_period_fulfillment_steps)
    if connection.table_exists?(:agency_notices) && !connection.column_exists?(:agency_notices, :linked_w2c_batch_id)
      run_transactional(amendment_links_migration, :up)
    end
    if connection.table_exists?(:form_941x_corrections) &&
        !connection.foreign_key_exists?(:form_941x_corrections, name: AddForm941xW2cCompositeFk::FK_NAME)
      run_transactional(form_941x_w2c_fk_migration, :up)
    end
    W2cCorrectionBatch.reset_column_information
    W2cCorrectionItem.reset_column_information
    AgencyNotice.reset_column_information
    Form941xCorrection.reset_column_information
  end

  it "omits W-2c from DemoShapeMigrationFunctions by default while DatabaseIntegrity includes it" do
    expect(DemoShapeMigrationFunctions.schema_sql("public", include_agency_notices: true, include_form_941x: true)).not_to include("w2c_correction_batches")
    included = DemoShapeMigrationFunctions.schema_sql("public", include_agency_notices: true, include_form_941x: true, include_w2c: true)
    expect(included).to include("agency_notices", "form_941x_corrections", "w2c_correction_batches", "W-2c correction rows")
    expect(DatabaseIntegrity.snapshot_sql).to include("w2c_correction_batches", "form_941x_corrections")
  end

  it "refuses to roll back the tables while 20261206030100 is still applied" do
    expect { run_transactional(create_migration, :down) }.to raise_error(
      ActiveRecord::IrreversibleMigration, /Roll back 20261206030100_protect_w2c_retained_documents before/
    )
    expect(connection.table_exists?(:w2c_correction_batches)).to be(true)
    expect(function_source("protect_retained_client_documents")).to include("w2c_correction_batches")
  end

  it "rolls both migrations down and up cleanly, restoring the 20261206020100 Form 941-X guards in between" do
    run_transactional(protect_migration, :down)
    {
      "protect_retained_client_documents" => %w[agency_notice_events form_941x_corrections],
      "protect_hard_retained_client_documents_update" => %w[agency_notice_documents form_941x_corrections],
      "revert_demo_company_to_legacy_shape" => %w[agency_notices form_941x_corrections]
    }.each do |name, kept_terms|
      source = function_source(name)
      kept_terms.each { |kept| expect(source).to include(kept) }
      expect(source).not_to include("w2c_correction_batches")
    end

    if connection.foreign_key_exists?(:form_941x_corrections, name: AddForm941xW2cCompositeFk::FK_NAME)
      run_transactional(form_941x_w2c_fk_migration, :down)
    end
    run_transactional(amendment_links_migration, :down) if connection.column_exists?(:agency_notices, :linked_w2c_batch_id)
    run_transactional(create_migration, :down)
    expect(connection.table_exists?(:w2c_correction_batches)).to be(false)
    expect(connection.table_exists?(:w2c_correction_items)).to be(false)

    run_transactional(create_migration, :up)
    run_transactional(protect_migration, :up)
    run_transactional(fulfillment_protect_migration, :up) if connection.table_exists?(:pay_period_fulfillment_steps)
    run_transactional(amendment_links_migration, :up) unless connection.column_exists?(:agency_notices, :linked_w2c_batch_id)
    unless connection.foreign_key_exists?(:form_941x_corrections, name: AddForm941xW2cCompositeFk::FK_NAME)
      run_transactional(form_941x_w2c_fk_migration, :up)
    end
    expect(function_source("protect_retained_client_documents")).to include("w2c_correction_batches", "form_941x_corrections", "agency_notice_events", "payroll_filing_records")
    expect(function_source("revert_demo_company_to_legacy_shape")).to include("w2c_correction_batches", "form_941x_corrections", "agency_notices")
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

    expect { run_transactional(create_migration, :down) }.to raise_error(ActiveRecord::IrreversibleMigration, /Roll back 20261206030100/)
    # Even with 20261206030100 no longer recorded, rows block the rollback.
    expect do
      ApplicationRecord.transaction do
        connection.execute("DELETE FROM schema_migrations WHERE version = '20261206030100'")
        create_migration.suppress_messages { create_migration.down }
      end
    end.to raise_error(ActiveRecord::IrreversibleMigration, /must be kept/)
    expect(connection.select_value("SELECT 1 FROM schema_migrations WHERE version = '20261206030100'")).to eq(1)
    expect(connection.table_exists?(:w2c_correction_batches)).to be(true)
  ensure
    if company
      TenantScope.as_system(reason: "Clean W-2c migration rollback fixture") do
        W2cCorrectionBatch.where(company_id: company.id).delete_all
        organization_id = company.organization_id
        with_audit_log_owner_escape_hatch { AuditLog.where(organization_id: organization_id).delete_all }
        Organization.where(id: organization_id).update_all(primary_company_id: nil)
        FinanceBook.where(organization_id: organization_id).delete_all
        Company.where(id: company.id).delete_all
        Organization.where(id: organization_id).delete_all
      end
    end
  end
end
