# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261214050517_create_external_workforce_snapshots")
require Rails.root.join("db/migrate/20261214050519_create_external_workforce_identity_mappings")
require Rails.root.join("db/migrate/20261215070000_create_external_workforce_cutoff_carry")
require Rails.root.join("db/migrate/20261215080000_create_external_workforce_statement_obligations")
require Rails.root.join("db/migrate/20261215100000_create_external_workforce_conversion")
require Rails.root.join("db/migrate/20261217090000_create_external_workforce_evidence_holds")
require Rails.root.join("db/migrate/20261217100000_create_check_non_clearing_proofs")

RSpec.describe "External workforce history migrations" do
  include ExternalWorkforceHistoryHelpers

  let(:tables) { %w[external_workforce_snapshots external_workforce_snapshot_records external_workforce_identity_mappings] }
  let(:functions) do
    %w[protect_external_workforce_snapshots protect_external_workforce_snapshot_records
       require_open_external_workforce_snapshot protect_external_workforce_identity_mappings]
  end

  def migrate(klass, direction)
    migration = KioskPlainIndexMigration.wrap(klass.new)
    migration.suppress_messages { migration.public_send(direction) }
  end

  # Check non-clearing proofs (p5.04), evidence holds (p5.01), conversion (p3.13), statement/obligation evidence (p3.14), and cutoff carry (p3.15) reference snapshots
  # or snapshot records, so they roll back first and return last.
  def roll_back_both
    migrate(CreateCheckNonClearingProofs, :down)
    migrate(CreateExternalWorkforceEvidenceHolds, :down)
    migrate(CreateExternalWorkforceConversion, :down)
    migrate(CreateExternalWorkforceStatementObligations, :down)
    migrate(CreateExternalWorkforceCutoffCarry, :down)
    migrate(CreateExternalWorkforceIdentityMappings, :down)
    migrate(CreateExternalWorkforceSnapshots, :down)
  end

  def reinstall_both
    migrate(CreateExternalWorkforceSnapshots, :up)
    migrate(CreateExternalWorkforceIdentityMappings, :up)
    migrate(CreateExternalWorkforceCutoffCarry, :up)
    migrate(CreateExternalWorkforceStatementObligations, :up)
    migrate(CreateExternalWorkforceConversion, :up)
    migrate(CreateExternalWorkforceEvidenceHolds, :up)
    migrate(CreateCheckNonClearingProofs, :up)
  end

  [ false, true ].each do |enforced|
    it "reverses and reinstalls the tables, guards and tenant policies with enforcement #{enforced}" do
      ApplicationRecord.with_connection do |connection|
        if enforced
          connection.execute("ALTER TABLE non_employee_checks ENABLE ROW LEVEL SECURITY")
          connection.execute("ALTER TABLE non_employee_checks FORCE ROW LEVEL SECURITY")
        end

        roll_back_both
        tables.each { |table| expect(connection.table_exists?(table)).to be(false) }
        functions.each { |name| expect(connection.select_value("SELECT to_regprocedure('#{name}()')::text")).to be_nil }

        reinstall_both
        tables.each { |table| expect(connection.table_exists?(table)).to be(true) }
        expect(connection.check_constraints(:external_workforce_snapshot_records).map(&:name))
          .to include("ext_workforce_records_payload_sha_check", "ext_workforce_records_bytesize_check")
        # The database, not application code, keeps one worker per employee.
        employee_index = connection.indexes(:external_workforce_identity_mappings).find { |index| index.name == "idx_ext_workforce_mappings_employee" }
        expect(employee_index).to have_attributes(unique: true, columns: %w[company_id source_system employee_id])
        expect(employee_index.where).to include("matched").and include("employee_id IS NOT NULL")
        expect(DatabaseIntegrity.verify!(connection)).to be(true)
        status = RlsDatabase.table_status(connection).index_by { |row| row.fetch("table") }
        tables.each do |table|
          expect(status.fetch(table)).to include("policy" => true, "enabled" => enforced, "forced" => enforced)
        end
      end
    end
  end

  it "refuses to roll back once snapshot evidence exists, even with RLS forced and no company scope" do
    company = aire_demo_company
    admin = create(:user, role: :org_admin, organization: company.organization, company: company)
    Dir.mktmpdir("ewh-migration") do |dir|
      write_bundle(dir, records: [ bundle_record("worker", aire_worker(11, first_name: "Ana", last_name: "Cruz")) ])
      TenantScope.with_company(company.id) do
        enable_phone_clock_for!(company, admin)
        ExternalWorkforceHistory::SnapshotImporter.new.import!(company: company,
          reader: ExternalWorkforceHistory::BundleReader.new(dir), authorize: ->(_locked) { admin })
      end
    end

    ApplicationRecord.with_connection do |connection|
      tables.each do |table|
        connection.execute("ALTER TABLE #{table} ENABLE ROW LEVEL SECURITY")
        connection.execute("ALTER TABLE #{table} FORCE ROW LEVEL SECURITY")
      end
      [ CreateExternalWorkforceIdentityMappings, CreateExternalWorkforceSnapshots ].each do |klass|
        expect do
          ApplicationRecord.transaction(requires_new: true) do
            connection.execute("RESET app.current_company_id")
            migrate(klass, :down)
          end
        end.to raise_error(ActiveRecord::IrreversibleMigration, /evidence must be retained/)
      end
      tables.each { |table| expect(connection.table_exists?(table)).to be(true) }
    end
  end
end
