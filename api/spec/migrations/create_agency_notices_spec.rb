# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261205170000_create_agency_notices")
require Rails.root.join("db/migrate/20261205170100_protect_agency_notice_retained_documents")
require Rails.root.join("db/migrate/20261206020100_protect_form_941x_retained_documents")
require Rails.root.join("db/migrate/20261206030100_protect_w2c_retained_documents")
require Rails.root.join("db/migrate/20261206120000_add_amendment_links_to_agency_notices")
require Rails.root.join("db/migrate/20261207060100_protect_fulfillment_step_proof_documents")

RSpec.describe "Agency notices migrations rollback and demo-revert safety", :ddl do
  self.use_transactional_tests = false

  let(:create_migration) { CreateAgencyNotices.new }
  let(:protect_migration) { ProtectAgencyNoticeRetainedDocuments.new }
  let(:form_941x_retention_migration) { ProtectForm941xRetainedDocuments.new }
  let(:w2c_protect_migration) { ProtectW2cRetainedDocuments.new }
  let(:amendment_links_migration) { AddAmendmentLinksToAgencyNotices.new }
  let(:fulfillment_protect_migration) { ProtectFulfillmentStepProofDocuments.new }

  def run_transactional(migration, direction)
    ApplicationRecord.transaction do
      migration.suppress_messages { migration.public_send(direction) }
    end
  end

  def ensure_agency_notice_migrations_up!
    connection = ApplicationRecord.connection
    run_transactional(create_migration, :up) unless connection.table_exists?(:agency_notices)
    run_transactional(protect_migration, :up)
    restore_form_941x_retention!
    restore_w2c_retention!
    restore_fulfillment_retention!
    restore_amendment_links!
    AgencyNotice.reset_column_information
  end

  # 20261205170100#up rewrites the shared retention guards without the later
  # Form 941-X and W-2c checks; replay 20261206020100#up and 20261206030100#up
  # so the current guards return.
  def restore_form_941x_retention!
    return unless ApplicationRecord.connection.table_exists?(:form_941x_corrections)

    run_transactional(form_941x_retention_migration, :up)
  end

  def restore_w2c_retention!
    return unless ApplicationRecord.connection.table_exists?(:w2c_correction_batches)

    run_transactional(w2c_protect_migration, :up)
  end

  def restore_fulfillment_retention!
    return unless ApplicationRecord.connection.table_exists?(:pay_period_fulfillment_steps)

    run_transactional(fulfillment_protect_migration, :up)
  end

  def restore_amendment_links!
    connection = ApplicationRecord.connection
    return unless connection.table_exists?(:agency_notices)
    return if connection.column_exists?(:agency_notices, :linked_w2c_batch_id)

    run_transactional(amendment_links_migration, :up)
  end

  it "defaults DemoShapeMigrationFunctions.schema_sql to omit agency_notices while DatabaseIntegrity includes it" do
    default_sql = DemoShapeMigrationFunctions.schema_sql("public")
    included_sql = DemoShapeMigrationFunctions.schema_sql("public", include_agency_notices: true)

    expect(default_sql).not_to include("agency_notices")
    expect(included_sql).to include("agency_notices")
    expect(DatabaseIntegrity.snapshot_sql).to include("agency_notices")
  end

  it "rolls down both agency notice migrations cleanly and keeps revert_demo_company_to_legacy_shape working without agency_notices" do
    organization = nil
    company = nil
    admin = nil
    conversion_id = nil

    TenantScope.as_system(reason: "Create legacy demo company for agency notice rollback check") do
      organization = create(:organization, slug: "an-mig-rb-#{SecureRandom.hex(4)}", client_limit: 5)
      live = create(:company, organization: organization, name: "Live Co Rollback Check")
      admin = create(:user, role: :org_admin, organization: organization, company: live, email: "an-mig-#{SecureRandom.hex(4)}@example.test")
      company = Company.create!(
        organization: organization,
        name: "Legacy Demo Rollback Check",
        payroll_environment: "migration_rehearsal",
        demo: false,
        test_workspace_purpose: "demo",
        migration_rehearsal_status: "ready",
        migration_rehearsal_created_by: admin,
        migration_rehearsal_created_at: 1.day.ago,
        migration_rehearsal_completed_at: 23.hours.ago,
        test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "an-mig-rb-demo" }
      )

      ApplicationRecord.transaction do
        conversion_id = ApplicationRecord.connection.select_value(
          "SELECT convert_demo_company_to_flag(#{company.id}, #{admin.id}, NOW())"
        ).to_i
      end
      expect(company.reload).to have_attributes(demo: true, payroll_environment: "live")
    end

    # Roll down 20261206120000, 20261206030100, and 20261206020100, then BOTH 20261205170100 and 20261205170000 so agency_notices is dropped
    run_transactional(amendment_links_migration, :down) if ApplicationRecord.connection.column_exists?(:agency_notices, :linked_w2c_batch_id)
    run_transactional(fulfillment_protect_migration, :down) if ApplicationRecord.connection.table_exists?(:pay_period_fulfillment_steps)
    run_transactional(w2c_protect_migration, :down) if ApplicationRecord.connection.table_exists?(:w2c_correction_batches)
    run_transactional(form_941x_retention_migration, :down) if ApplicationRecord.connection.table_exists?(:form_941x_corrections)
    run_transactional(protect_migration, :down)
    run_transactional(create_migration, :down)
    expect(ApplicationRecord.connection.table_exists?(:agency_notices)).to be(false)

    # Demo revert DB function MUST succeed without PG::UndefinedTable when agency_notices is absent
    reverted_links = nil
    ApplicationRecord.transaction do
      reverted_links = ApplicationRecord.connection.select_value(
        "SELECT revert_demo_company_to_legacy_shape(#{conversion_id}, #{admin.id}, true, NOW())"
      ).to_i
    end
    expect(reverted_links).to eq(0)
    expect(company.reload).to have_attributes(
      demo: false,
      payroll_environment: "migration_rehearsal",
      test_workspace_purpose: "demo"
    )

    # Roll all migrations back up and verify full DatabaseIntegrity
    run_transactional(create_migration, :up)
    run_transactional(protect_migration, :up)
    restore_form_941x_retention!
    restore_w2c_retention!
    restore_fulfillment_retention!
    restore_amendment_links!
    expect(DatabaseIntegrity.verify!).to be(true)
  ensure
    ensure_agency_notice_migrations_up!
    if organization&.persisted?
      TenantScope.as_system(reason: "Clean agency notice migration rollback fixtures") do
        ApplicationRecord.transaction do
          ApplicationRecord.connection.execute("ALTER TABLE demo_shape_conversions DISABLE TRIGGER demo_shape_conversions_append_only")
          ApplicationRecord.connection.execute("DELETE FROM demo_shape_conversions WHERE organization_id = #{organization.id}")
          ApplicationRecord.connection.execute("ALTER TABLE demo_shape_conversions ENABLE TRIGGER demo_shape_conversions_append_only")
          with_audit_log_owner_escape_hatch { AuditLog.where(organization_id: organization.id).delete_all }
          Company.where(organization_id: organization.id).update_all(migration_rehearsal_created_by_id: nil)
          User.where(organization_id: organization.id).delete_all
          Organization.where(id: organization.id).update_all(primary_company_id: nil)
          FinanceBook.where(organization_id: organization.id).delete_all
          Company.where(organization_id: organization.id).delete_all
          Organization.where(id: organization.id).delete_all
        end
      end
    end
  end
end
