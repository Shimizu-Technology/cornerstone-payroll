# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261120150000_separate_annual_filing_agencies")
require Rails.root.join("db/migrate/20261205130000_add_lineage_to_payroll_filing_records")
require Rails.root.join("db/migrate/20261205130050_add_payroll_filing_record_lineage_indexes")
require Rails.root.join("db/migrate/20261205130100_validate_and_swap_payroll_filing_record_lineage")
require Rails.root.join("db/migrate/20261205160050_add_payroll_filing_event_correction_record_index")
require Rails.root.join("db/migrate/20261205160100_validate_payroll_filing_event_idempotency_binding")
require Rails.root.join("db/migrate/20261205170100_protect_agency_notice_retained_documents")
require Rails.root.join("db/migrate/20261206020100_protect_form_941x_retained_documents")
require Rails.root.join("db/migrate/20261206030100_protect_w2c_retained_documents")
require Rails.root.join("db/migrate/20261207060100_protect_fulfillment_step_proof_documents")

RSpec.describe SeparateAnnualFilingAgencies, :ddl do
  self.use_transactional_tests = false

  let(:migration) { described_class.new.tap { |m| m.verbose = false } }
  let(:add_lineage) { AddLineageToPayrollFilingRecords.new.tap { |m| m.verbose = false } }
  let(:index_lineage) { AddPayrollFilingRecordLineageIndexes.new.tap { |m| m.verbose = false } }
  let(:validate_lineage) { ValidateAndSwapPayrollFilingRecordLineage.new.tap { |m| m.verbose = false } }
  let(:amendment_indexes) { AddPayrollFilingEventCorrectionRecordIndex.new.tap { |m| m.verbose = false } }
  let(:validate_idempotency) { ValidatePayrollFilingEventIdempotencyBinding.new.tap { |m| m.verbose = false } }
  let(:agency_notice_retention_migration) { ProtectAgencyNoticeRetainedDocuments.new.tap { |m| m.verbose = false } }
  let(:form_941x_retention_migration) { ProtectForm941xRetainedDocuments.new.tap { |m| m.verbose = false } }
  let(:w2c_retention_migration) { ProtectW2cRetainedDocuments.new.tap { |m| m.verbose = false } }
  let(:fulfillment_retention_migration) { ProtectFulfillmentStepProofDocuments.new.tap { |m| m.verbose = false } }

  def run_transactional(mig, direction)
    ApplicationRecord.transaction { mig.public_send(direction) }
  end

  def filing(company, **extra)
    PayrollFilingRecord.create!(company: company, filing_type: "w2_gu_w3_ss", tax_year: 2024,
      status: "submitted", submitted_at: 2.years.ago, confirmation_number: "OLD", source_fingerprint: "a" * 64, **extra)
  end

  def ensure_migrations_restored!
    connection = ApplicationRecord.connection
    run_transactional(migration, :up) unless connection.column_exists?(:payroll_filing_records, :agency)
    run_transactional(add_lineage, :up) unless connection.column_exists?(:payroll_filing_records, :filing_kind)
    index_lineage.up unless connection.index_exists?(:payroll_filing_records, name: "idx_payroll_filings_active_original_quarterly")
    run_transactional(validate_lineage, :up) if connection.index_exists?(:payroll_filing_records, name: "idx_payroll_filings_annual_identity")
    amendment_indexes.up
    run_transactional(validate_idempotency, :up)
    run_transactional(agency_notice_retention_migration, :up) if connection.table_exists?(:agency_notices)
    run_transactional(form_941x_retention_migration, :up) if connection.table_exists?(:form_941x_corrections)
    run_transactional(w2c_retention_migration, :up) if connection.table_exists?(:w2c_correction_batches)
    run_transactional(fulfillment_retention_migration, :up) if connection.table_exists?(:pay_period_fulfillment_steps)
  end

  it "preserves prior-year W-2 history as unassigned across rollback and migration" do
    organization = create(:organization, slug: "sep-agency-#{SecureRandom.hex(6)}")
    company = create(:company, organization: organization)
    old = filing(company)
    prior1099 = filing(company, filing_type: "form_1099_nec")
    actor = create(:user, company: company, organization: organization)
    document = create(:client_document, company: company, uploaded_by: actor, category: "filing_evidence", visible_to_client: false)
    event = PayrollFilingEvent.create!(payroll_filing_record: old, company: company, recorded_by: actor,
      evidence_document: document, event_type: "submitted", to_status: "submitted", occurred_at: 2.years.ago,
      reference_number: "OLD", preparer_name: actor.name, source_fingerprint: "a" * 64, idempotency_key: SecureRandom.uuid)

    run_transactional(validate_lineage, :down)
    index_lineage.down
    run_transactional(add_lineage, :down)
    run_transactional(migration, :down)
    run_transactional(migration, :up)
    run_transactional(add_lineage, :up)
    index_lineage.up
    run_transactional(validate_lineage, :up)
    amendment_indexes.up
    run_transactional(validate_idempotency, :up)
    run_transactional(agency_notice_retention_migration, :up) if ApplicationRecord.connection.table_exists?(:agency_notices)
    run_transactional(form_941x_retention_migration, :up) if ApplicationRecord.connection.table_exists?(:form_941x_corrections)
    run_transactional(w2c_retention_migration, :up) if ApplicationRecord.connection.table_exists?(:w2c_correction_batches)
    run_transactional(fulfillment_retention_migration, :up) if ApplicationRecord.connection.table_exists?(:pay_period_fulfillment_steps)

    PayrollFilingRecord.reset_column_information
    PayrollFilingEvent.reset_column_information
    expect(old.reload).to have_attributes(agency: "legacy", confirmation_number: "OLD", tax_year: 2024)
    expect(prior1099.reload.agency).to eq("drt")
    expect(event.reload).to have_attributes(reference_number: "OLD", evidence_document_id: document.id, payroll_filing_record_id: old.id)
  ensure
    ensure_migrations_restored!
    if company&.persisted?
      ApplicationRecord.transaction do
        ApplicationRecord.connection.execute("SET LOCAL session_replication_role = replica")
        PayrollFilingEvent.where(company_id: company.id).delete_all
        PayrollFilingRecord.where(company_id: company.id).delete_all
        ClientDocument.where(company_id: company.id).delete_all
      end
      actor.destroy! if actor&.persisted?
      company.destroy!
    end
    organization.delete if organization&.persisted? && !Company.where(organization_id: organization.id).exists?
    DdlStatementCache.reset!
  end

  it "refuses rollback with a count instead of discarding agency records" do
    organization = create(:organization, slug: "sep-agency-#{SecureRandom.hex(6)}")
    company = create(:company, organization: organization)
    old = filing(company, agency: "drt")
    expect { run_transactional(migration, :down) }.to raise_error(ActiveRecord::IrreversibleMigration, /1 agency filing record/)
    expect(old.reload.agency).to eq("drt")
  ensure
    if company&.persisted?
      PayrollFilingRecord.where(company_id: company.id).delete_all
      company.destroy!
    end
    organization.delete if organization&.persisted? && !Company.where(organization_id: organization.id).exists?
    DdlStatementCache.reset!
  end
end
