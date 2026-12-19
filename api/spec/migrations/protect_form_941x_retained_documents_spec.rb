# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261206020100_protect_form_941x_retained_documents")
require Rails.root.join("db/migrate/20261206030100_protect_w2c_retained_documents")
require Rails.root.join("db/migrate/20261207060100_protect_fulfillment_step_proof_documents")

RSpec.describe ProtectForm941xRetainedDocuments, :ddl do
  self.use_transactional_tests = false

  let(:migration) { described_class.new.tap { |m| m.verbose = false } }
  let(:w2c_retention_migration) { ProtectW2cRetainedDocuments.new.tap { |m| m.verbose = false } }
  let(:fulfillment_retention_migration) { ProtectFulfillmentStepProofDocuments.new.tap { |m| m.verbose = false } }

  def run_transactional(direction)
    ApplicationRecord.transaction { migration.public_send(direction) }
  end

  def restore_w2c_retention!
    ApplicationRecord.transaction { w2c_retention_migration.up } if ApplicationRecord.connection.table_exists?(:w2c_correction_batches)
    ApplicationRecord.transaction { fulfillment_retention_migration.up } if ApplicationRecord.connection.table_exists?(:pay_period_fulfillment_steps)
  end

  def retention_function_source
    ApplicationRecord.connection.select_value(
      "SELECT prosrc FROM pg_proc WHERE proname = 'protect_retained_client_documents' AND pronamespace = current_schema()::regnamespace"
    )
  end

  it "refuses to roll back while Form 941-X corrections exist and keeps the current guards" do
    token = SecureRandom.hex(4)
    organization = nil
    company = nil
    TenantScope.as_system(reason: "Create Form 941-X rollback guard fixtures") do
      organization = create(:organization, slug: "f941x-rb-#{token}")
      company = create(:company, organization: organization, name: "Form 941-X Rollback Co #{token}")
      Form941xCorrection.create!(company: company, tax_year: 2026, quarter: 3, sequence_number: 1,
        process_type: "underreported", amendment_track: "adjustment")
    end

    expect { run_transactional(:down) }.to raise_error(ActiveRecord::IrreversibleMigration, /Form 941-X corrections exist/)
    expect(retention_function_source).to include("form_941x_corrections")
    expect(DatabaseIntegrity.verify!).to be(true)
  ensure
    if company
      TenantScope.as_system(reason: "Clean Form 941-X rollback guard fixtures") do
        Form941xCorrection.where(company_id: company.id).delete_all
        Organization.where(id: organization.id).update_all(primary_company_id: nil)
        FinanceBook.where(organization_id: organization.id).delete_all
        Company.where(id: company.id).delete_all
        Organization.where(id: organization.id).delete_all
      end
    end
  end

  it "rolls back cleanly when no corrections exist and restores the guards on up" do
    expect(TenantScope.as_system(reason: "Check Form 941-X rows before rollback") { Form941xCorrection.count }).to eq(0)

    run_transactional(:down)
    expect(retention_function_source).not_to include("form_941x_corrections")

    run_transactional(:up)
    expect(retention_function_source).to include("form_941x_corrections")
    restore_w2c_retention!
    expect(DatabaseIntegrity.verify!).to be(true)
  ensure
    run_transactional(:up)
    restore_w2c_retention!
  end
end
