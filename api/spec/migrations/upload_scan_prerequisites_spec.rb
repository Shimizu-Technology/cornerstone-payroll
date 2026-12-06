# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261206200000_create_employee_signed_form_upload_scans")
require Rails.root.join("db/migrate/20261206200100_add_scan_status_to_staff_uploads")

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
          expect(connection.check_constraints(table).map(&:name)).to include("#{table}_#{column}_check")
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

    it "can't be rolled back once a staff upload holds a scanner result" do
      Timecard.create!(company: create(:company), image_url: "x/original.jpg", image_hash: SecureRandom.hex(32),
        ocr_status: "pending", scan_status: "clean")
      expect { ApplicationRecord.transaction(requires_new: true) { described_class.new.down } }
        .to raise_error(ActiveRecord::IrreversibleMigration, /timecards.scan_status/)
      expect(ApplicationRecord.connection.column_exists?(:timecards, :scan_status)).to be(true)
    end
  end
end
