# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261202140100_create_employee_signed_form_uploads")
require Rails.root.join("db/migrate/20261202160000_add_corrects_election_to_employee_w4_elections")
require Rails.root.join("db/migrate/20261202180100_create_digital_w9_tables")
require Rails.root.join("db/migrate/20261206220000_create_employee_signed_form_upload_scans")
require Rails.root.join("db/migrate/20261220130000_add_onboarding_form_requests_and_w9_intake")
require Rails.root.join("db/migrate/20261222120000_add_w9_links_to_onboarding_form_sends")

RSpec.describe CreateEmployeeSignedFormUploads do
  [ false, true ].each do |enforced|
    it "reverses and reinstalls the table, target indexes, guards and tenant policy with enforcement #{enforced}" do
      ApplicationRecord.with_connection do |connection|
        if enforced
          connection.execute("ALTER TABLE non_employee_checks ENABLE ROW LEVEL SECURITY")
          connection.execute("ALTER TABLE non_employee_checks FORCE ROW LEVEL SECURITY")
        end

        # Later FKs rely on employee_signed_form_uploads and the same-worker index this migration owns.
        w9_tables = CreateDigitalW9Tables.new
        # onboarding_form_requests references the W-9 invites, so it comes off first and goes back last.
        # Bulk W-9 sends reference the W-9 invites too: off first, back last.
        w9_sends = AddW9LinksToOnboardingFormSends.new
        w9_sends.suppress_messages { w9_sends.down }
        onboarding_requests = AddOnboardingFormRequestsAndW9Intake.new
        onboarding_requests.suppress_messages { onboarding_requests.down }
        w9_tables.suppress_messages { w9_tables.down }
        AddCorrectsElectionToEmployeeW4Elections.new.down
        CreateEmployeeSignedFormUploadScans.new.down
        described_class.new.down
        expect(connection.table_exists?(:employee_signed_form_uploads)).to be(false)

        described_class.new.up
        CreateEmployeeSignedFormUploadScans.new.up
        AddCorrectsElectionToEmployeeW4Elections.new.up
        w9_tables.suppress_messages { w9_tables.up }
        onboarding_requests.suppress_messages { onboarding_requests.up }
        w9_sends.suppress_messages { w9_sends.up }
        expect(connection.table_exists?(:employee_signed_form_uploads)).to be(true)
        expect(DatabaseIntegrity.verify!(connection)).to be(true)

        status = RlsDatabase.table_status(connection).index_by { |row| row.fetch("table") }
        expect(status.fetch("employee_signed_form_uploads"))
          .to include("policy" => true, "enabled" => enforced, "forced" => enforced)
      end
    end
  end

  it "rejects UPDATE, DELETE, and TRUNCATE at the database boundary" do
    company = create(:company)
    employee = create(:employee, company: company)
    actor = create(:user, company: company, role: "admin")
    election = employee.employee_w4_elections.create!(
      company: company,
      effective_on: Date.new(2026, 2, 1),
      filing_status: "single",
      w4_form_version: 2026,
      w4_signed_on: Date.new(2026, 1, 20),
      received_on: Date.new(2026, 1, 21),
      receipt_method: "paper",
      source: "paper",
      reason: "Paper W-4",
      created_by: actor
    )
    upload = EmployeeSignedFormUpload.create!(
      company: company,
      employee: employee,
      uploaded_by: actor,
      form_kind: "w4",
      employee_w4_election: election,
      received_on: Date.new(2026, 1, 21),
      form_year: 2026,
      legibility_confirmed_at: Time.current,
      original_filename: "w4-signed.pdf",
      content_type: "application/pdf",
      byte_size: 24,
      sha256: Digest::SHA256.hexdigest("%PDF-1.4 immutable-test"),
      storage_key: "signed_forms/company_#{company.id}/w4/2026/01/#{SecureRandom.uuid}.pdf",
      scan_status: "not_scanned",
      linked_to_legacy_source: false
    )

    expect do
      EmployeeSignedFormUpload.transaction(requires_new: true) do
        upload.update_columns(notes: "Tampered")
      end
    end.to raise_error(ActiveRecord::StatementInvalid, /append-only/)

    expect do
      EmployeeSignedFormUpload.transaction(requires_new: true) do
        upload.delete
      end
    end.to raise_error(ActiveRecord::StatementInvalid, /append-only/)

    expect do
      EmployeeSignedFormUpload.transaction(requires_new: true) do
        ApplicationRecord.with_connection { |connection| connection.execute("TRUNCATE employee_signed_form_uploads CASCADE") }
      end
    end.to raise_error(ActiveRecord::StatementInvalid, /append-only/)
  end
end
