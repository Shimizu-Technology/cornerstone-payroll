# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261206220000_create_employee_signed_form_upload_scans")
require Rails.root.join("db/migrate/20261206220100_add_scan_status_to_staff_uploads")
require Rails.root.join("db/migrate/20261206220200_index_pending_staff_upload_scans")

RSpec.describe "Upload scan prerequisite migrations" do
  def signed_w9
    company = create(:company)
    actor = create(:user, company: company, role: "admin")
    EmployeeSignedFormUpload.create!(
      company: company, employee: create(:employee, company: company), uploaded_by: actor, form_kind: "w9",
      received_on: Date.current, legibility_confirmed_at: Time.current, original_filename: "w9.pdf",
      content_type: "application/pdf", byte_size: 24, sha256: Digest::SHA256.hexdigest(SecureRandom.hex),
      scan_status: "pending", storage_key: "signed_forms/company_#{company.id}/w9/#{SecureRandom.uuid}.pdf"
    )
  end

  describe CreateEmployeeSignedFormUploadScans do
    [ false, true ].each do |enforced|
      it "reverses and reinstalls the table, guards and tenant policy with enforcement #{enforced}" do
        ApplicationRecord.with_connection do |connection|
          if enforced
            connection.execute("ALTER TABLE non_employee_checks ENABLE ROW LEVEL SECURITY")
            connection.execute("ALTER TABLE non_employee_checks FORCE ROW LEVEL SECURITY")
          end

          described_class.new.down
          expect(connection.table_exists?(:employee_signed_form_upload_scans)).to be(false)
          expect(connection.select_value("SELECT to_regprocedure('guard_employee_signed_form_upload_scan_change()')::text")).to be_nil

          described_class.new.up
          expect(connection.table_exists?(:employee_signed_form_upload_scans)).to be(true)
          expect(DatabaseIntegrity.verify!(connection)).to be(true)
          status = RlsDatabase.table_status(connection).index_by { |row| row.fetch("table") }
          expect(status.fetch("employee_signed_form_upload_scans"))
            .to include("policy" => true, "enabled" => enforced, "forced" => enforced)
        end
      end
    end

    it "can't be rolled back once a scan result is recorded" do
      expect(signed_w9.scan_state).to be_present
      expect { ApplicationRecord.transaction(requires_new: true) { described_class.new.down } }
        .to raise_error(ActiveRecord::IrreversibleMigration, /roll forward/)
      expect(ApplicationRecord.connection.table_exists?(:employee_signed_form_upload_scans)).to be(true)
    end

    it "sees recorded results under forced RLS and never drops them" do
      expect(signed_w9.scan_state).to be_present
      ApplicationRecord.with_connection do |connection|
        connection.execute("ALTER TABLE employee_signed_form_upload_scans ENABLE ROW LEVEL SECURITY")
        connection.execute("ALTER TABLE employee_signed_form_upload_scans FORCE ROW LEVEL SECURITY")
        expect { ApplicationRecord.transaction(requires_new: true) { described_class.new.down } }
          .to raise_error(ActiveRecord::IrreversibleMigration, /roll forward/)

        # An owner the policy applies to fails closed instead of seeing no rows.
        role = "signed_form_scan_owner_#{SecureRandom.hex(4)}"
        connection.execute("CREATE ROLE #{role} NOLOGIN NOSUPERUSER NOBYPASSRLS")
        connection.execute("ALTER TABLE employee_signed_form_upload_scans OWNER TO #{role}")
        expect do
          ApplicationRecord.transaction(requires_new: true) do
            connection.execute("SET LOCAL ROLE #{role}")
            described_class.new.down
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
        expect(connection.table_exists?(:employee_signed_form_upload_scans)).to be(true)
        expect(EmployeeSignedFormUploadScan.count).to eq(1)
      end
    end

    it "rolls back an empty table under forced RLS" do
      ApplicationRecord.with_connection do |connection|
        connection.execute("ALTER TABLE employee_signed_form_upload_scans ENABLE ROW LEVEL SECURITY")
        connection.execute("ALTER TABLE employee_signed_form_upload_scans FORCE ROW LEVEL SECURITY")
        described_class.new.down
        expect(connection.table_exists?(:employee_signed_form_upload_scans)).to be(false)
      end
    end
  end

  describe AddScanStatusToStaffUploads do
    it "adds not_scanned columns with checks, writes no rows, and reverses cleanly" do
      timecard = Timecard.create!(company: create(:company), image_url: "x/original.jpg", image_hash: SecureRandom.hex(32),
        ocr_status: "pending")
      ApplicationRecord.with_connection do |connection|
        described_class.new.down
        described_class::COLUMNS.each { |table, column| expect(connection.column_exists?(table, column)).to be(false) }
        before = connection.select_value("SELECT updated_at FROM timecards WHERE id = #{timecard.id}")

        described_class.new.up
        described_class::COLUMNS.each do |table, column|
          definition = connection.columns(table).find { |item| item.name == column.to_s }
          expect(definition).to have_attributes(null: false, default: "not_scanned")
          check = connection.check_constraints(table).find { |item| item.name == "#{table}_#{column}_check" }
          expect(check).to be_validated
        end
        expect(connection.select_value("SELECT updated_at FROM timecards WHERE id = #{timecard.id}")).to eq(before)
        expect(connection.select_value("SELECT scan_status FROM timecards WHERE id = #{timecard.id}")).to eq("not_scanned")
        expect { ApplicationRecord.transaction(requires_new: true) { Timecard.where(id: timecard.id).update_all(scan_status: "unknown") } }
          .to raise_error(ActiveRecord::CheckViolation)
      ensure
        described_class::COLUMNS.each_key { |table| table.to_s.classify.safe_constantize&.reset_column_information }
        Company.reset_column_information
      end
    end

    it "can't be rolled back once a staff upload holds a scanner result, even under forced RLS" do
      Timecard.create!(company: create(:company), image_url: "x/original.jpg", image_hash: SecureRandom.hex(32),
        ocr_status: "pending", scan_status: "clean")
      ApplicationRecord.with_connection do |connection|
        described_class::COLUMNS.each_key do |table|
          connection.execute("ALTER TABLE #{table} ENABLE ROW LEVEL SECURITY")
          connection.execute("ALTER TABLE #{table} FORCE ROW LEVEL SECURITY")
        end
        expect { ApplicationRecord.transaction(requires_new: true) { described_class.new.down } }
          .to raise_error(ActiveRecord::IrreversibleMigration, /timecards.scan_status/)
        described_class::COLUMNS.each { |table, column| expect(connection.column_exists?(table, column)).to be(true) }
      end
    end

    it "rolls back and reapplies under forced RLS when no scanner result exists" do
      ApplicationRecord.with_connection do |connection|
        described_class::COLUMNS.each_key do |table|
          connection.execute("ALTER TABLE #{table} ENABLE ROW LEVEL SECURITY")
          connection.execute("ALTER TABLE #{table} FORCE ROW LEVEL SECURITY")
        end
        described_class.new.down
        described_class::COLUMNS.each { |table, column| expect(connection.column_exists?(table, column)).to be(false) }
        described_class.new.up
        described_class.new.up
        described_class::COLUMNS.each { |table, column| expect(connection.column_exists?(table, column)).to be(true) }
      ensure
        described_class::COLUMNS.each_key { |table| table.to_s.classify.safe_constantize&.reset_column_information }
      end
    end
  end

  describe IndexPendingStaffUploadScans do
    self.use_transactional_tests = false

    it "builds and removes the pending scan indexes concurrently" do
      ApplicationRecord.with_connection do |connection|
        original_search_path = connection.schema_search_path
        schema = "pending_scan_indexes_#{SecureRandom.hex(6)}"
        connection.execute("CREATE SCHEMA #{schema}")
        connection.schema_search_path = schema
        described_class::COLUMNS.each do |table, column|
          connection.execute("CREATE TABLE #{table} (id bigint PRIMARY KEY, #{column} varchar NOT NULL, updated_at timestamp NOT NULL)")
        end
        original_timeout = connection.select_value("SHOW lock_timeout")

        described_class.new.up
        described_class.new.up
        # An interrupted concurrent build leaves an invalid index; a rerun rebuilds it.
        connection.execute(<<~SQL)
          UPDATE pg_index SET indisvalid = false
          WHERE indexrelid = '#{schema}.#{described_class.index_name(:timecards)}'::regclass
        SQL
        expect(connection.indexes(:timecards).sole.valid?).to be(false)
        described_class.new.up

        described_class::COLUMNS.each do |table, column|
          expect(connection.indexes(table).sole).to have_attributes(
            name: described_class.index_name(table), columns: [ column.to_s, "updated_at" ],
            where: "((#{column})::text = 'pending'::text)", valid?: true
          )
        end
        expect(connection.select_value("SHOW lock_timeout")).to eq(original_timeout)

        described_class.new.down
        described_class::COLUMNS.each_key { |table| expect(connection.indexes(table)).to be_empty }
        expect(connection.select_value("SHOW lock_timeout")).to eq(original_timeout)
      ensure
        connection.schema_search_path = original_search_path
        SpecSchemaCleanup.drop_schema_cascade!(connection, schema)
      end
    end
  end
end
