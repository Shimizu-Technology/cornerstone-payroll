# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261215100000_create_external_workforce_conversion")

RSpec.describe CreateExternalWorkforceConversion do
  include ExternalWorkforceConversionHelpers

  let(:tables) { %w[external_workforce_conversion_runs external_workforce_conversion_items external_workforce_conversion_links] }
  let(:functions) do
    %w[protect_external_workforce_conversion_runs protect_external_workforce_conversion_items protect_external_workforce_conversion_links]
  end

  def migrate(direction)
    migration = described_class.new
    migration.suppress_messages { migration.public_send(direction) }
  end

  it "uses the version reserved for p3.13" do
    expect(described_class.name).to eq("CreateExternalWorkforceConversion")
    expect(File.exist?(Rails.root.join("db/migrate/20261215100000_create_external_workforce_conversion.rb"))).to be(true)
  end

  [ false, true ].each do |enforced|
    it "reverses and reinstalls the empty tables, guards and tenant policies with enforcement #{enforced}" do
      ApplicationRecord.with_connection do |connection|
        if enforced
          connection.execute("ALTER TABLE non_employee_checks ENABLE ROW LEVEL SECURITY")
          connection.execute("ALTER TABLE non_employee_checks FORCE ROW LEVEL SECURITY")
        end

        migrate(:down)
        tables.each { |table| expect(connection.table_exists?(table)).to be(false) }
        functions.each { |name| expect(connection.select_value("SELECT to_regprocedure('#{name}()')::text")).to be_nil }

        migrate(:up)
        tables.each { |table| expect(connection.table_exists?(table)).to be(true) }
        tables.each do |table|
          company_column = connection.columns(table).find { |column| column.name == "company_id" }
          expect(company_column.null).to be(false)
          expect(connection.foreign_keys(table).map(&:to_table)).to include("companies")
        end
        # Tenant-scoped composite keys: an item, link or run can only point at rows of its own company.
        keys = connection.foreign_keys(:external_workforce_conversion_items).map { |key| [ key.to_table, Array(key.column) ] }
        expect(keys).to include([ "external_workforce_conversion_runs", %w[run_id company_id] ],
          [ "external_workforce_snapshot_records", %w[source_record_id company_id] ])
        expect(connection.indexes(:external_workforce_conversion_items).find { |index| index.name == "idx_ext_conversion_items_one_conversion" })
          .to have_attributes(unique: true)
        expect(DatabaseIntegrity.verify!(connection)).to be(true)
        unvalidated_fks = connection.select_values(<<~SQL.squish)
          SELECT conname FROM pg_constraint
          WHERE conrelid IN (
            'external_workforce_conversion_runs'::regclass,
            'external_workforce_conversion_items'::regclass,
            'external_workforce_conversion_links'::regclass
          ) AND contype = 'f' AND NOT convalidated
        SQL
        expect(unvalidated_fks).to be_empty
        status = RlsDatabase.table_status(connection).index_by { |row| row.fetch("table") }
        tables.each { |table| expect(status.fetch(table)).to include("policy" => true, "enabled" => enforced, "forced" => enforced) }
      end
    end
  end

  it "refuses to roll back once conversion provenance exists, even with RLS forced and no company scope" do
    organization = create(:organization)
    company = aire_demo_company(organization: organization)
    admin = create(:user, role: :org_admin, organization: organization, company: company)
    ana = create(:employee, company: company, first_name: "Ana", last_name: "Cruz")
    enable_phone_clock_for!(company, admin)
    snapshot = import_history!(company, admin, [ bundle_record("worker", aire_worker(11, first_name: "Ana", last_name: "Cruz")) ])
    match_worker!(company, admin, 11, ana)
    convert_snapshot!(company, admin, snapshot)

    ApplicationRecord.with_connection do |connection|
      tables.each do |table|
        connection.execute("ALTER TABLE #{table} ENABLE ROW LEVEL SECURITY")
        connection.execute("ALTER TABLE #{table} FORCE ROW LEVEL SECURITY")
      end
      expect do
        ApplicationRecord.transaction(requires_new: true) do
          connection.execute("RESET app.current_company_id")
          migrate(:down)
        end
      end.to raise_error(ActiveRecord::IrreversibleMigration, /provenance must be retained/)
      tables.each { |table| expect(connection.table_exists?(table)).to be(true) }
    end
  end

  it "keeps conversion rows from being deleted, rewritten at the source, or moved off their native target" do
    organization = create(:organization)
    company = aire_demo_company(organization: organization)
    admin = create(:user, role: :org_admin, organization: organization, company: company)
    ana = create(:employee, company: company, first_name: "Ana", last_name: "Cruz")
    enable_phone_clock_for!(company, admin)
    snapshot = import_history!(company, admin, [ bundle_record("worker", aire_worker(11, first_name: "Ana", last_name: "Cruz")),
                                                 bundle_record("time_category", aire_category(1, name: "Front desk")) ])
    match_worker!(company, admin, 11, ana)
    convert_snapshot!(company, admin, snapshot)
    TenantScope.with_company(company.id) do
      item = ExternalWorkforceConversionItem.find_by!(record_type: "time_category")
      expect { ApplicationRecord.transaction(requires_new: true) { item.delete } }.to raise_error(ActiveRecord::StatementInvalid, /retained provenance/)
      expect { ApplicationRecord.transaction(requires_new: true) { item.update_columns(target_id: item.target_id + 1) } }
        .to raise_error(ActiveRecord::StatementInvalid, /keeps its native target/)
      expect { ApplicationRecord.transaction(requires_new: true) { item.update_columns(source_id: "999") } }
        .to raise_error(ActiveRecord::StatementInvalid, /source identity is immutable/)
      expect { ApplicationRecord.transaction(requires_new: true) { item.update_columns(payload_sha256: "0" * 64) } }
        .to raise_error(ActiveRecord::StatementInvalid, /source identity is immutable/)
      item.reload # the failed updates above changed the in-memory copy only
      run = ExternalWorkforceConversionRun.sole
      expect { ApplicationRecord.transaction(requires_new: true) { run.delete } }.to raise_error(ActiveRecord::StatementInvalid, /retained provenance/)
      # A second conversion of the same source record (from another snapshot) is refused by the database, not just the application.
      second_snapshot = import_history!(company, admin, [ bundle_record("time_category", aire_category(1, name: "Front desk")) ],
        key: "aire-second", exported_at: "2026-12-08T09:00:00Z")
      second_record = ExternalWorkforceSnapshotRecord.find_by!(snapshot_id: second_snapshot.id, record_type: "time_category")
      expect do
        ApplicationRecord.transaction(requires_new: true) do
          other = ExternalWorkforceConversionRun.create!(company: company, source_system: "aire", snapshot: second_snapshot, started_by_user: admin,
            last_attempt_by_user: admin, started_at: Time.current, last_attempt_at: Time.current)
          ExternalWorkforceConversionItem.create!(company: company, source_system: "aire", run: other, snapshot: second_snapshot,
            source_record_id: second_record.id, record_type: item.record_type, source_id: item.source_id, payload_sha256: second_record.payload_sha256,
            disposition: "converted", target_type: "TimekeepingWorkCategory", target_id: item.target_id + 1, last_attempt_at: Time.current,
            converted_at: Time.current)
        end
      end.to raise_error(ActiveRecord::RecordNotUnique, /idx_ext_conversion_items_one_conversion/)
      link_error = ExternalWorkforceConversionLink.new(company: company, source_system: "aire", run: run, link_type: "worker_category",
        from_item: item, to_item: ExternalWorkforceConversionItem.find_by!(record_type: "worker"), details: {}, created_at: Time.current)
      link_error.save!
      expect { ApplicationRecord.transaction(requires_new: true) { ExternalWorkforceConversionLink.where(id: link_error.id).delete_all } }
        .to raise_error(ActiveRecord::StatementInvalid, /append-only/)
      # Lifecycle CHECK constraints explicitly enforce NOT NULL (no SQL NULL bypass).
      expect do
        ApplicationRecord.transaction(requires_new: true) do
          ExternalWorkforceConversionItem.new(company: company, source_system: "aire", run: run, snapshot: snapshot,
            source_record_id: second_record.id, record_type: "time_category", source_id: "999", payload_sha256: second_record.payload_sha256,
            disposition: "failed", reason_code: nil, reason: "Missing code", owner: "operator", last_attempt_at: Time.current).save!(validate: false)
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /ext_conversion_items_reason_check/)
    end
  end
end
