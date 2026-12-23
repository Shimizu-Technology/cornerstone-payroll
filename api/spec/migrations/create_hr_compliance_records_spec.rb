# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261130142000_create_hr_compliance_records")
require Rails.root.join("db/migrate/20261202140100_create_employee_signed_form_uploads")
require Rails.root.join("db/migrate/20261206220000_create_employee_signed_form_upload_scans")
require Rails.root.join("db/migrate/20261202160000_add_corrects_election_to_employee_w4_elections")
require Rails.root.join("db/migrate/20261202180100_create_digital_w9_tables")
require Rails.root.join("db/migrate/20261220130000_add_onboarding_form_requests_and_w9_intake")
require Rails.root.join("db/migrate/20261222120000_add_w9_links_to_onboarding_form_sends")

RSpec.describe CreateHrComplianceRecords do
  [ false, true ].each do |enforced|
    it "rolls back and reinstalls the tables with enforcement #{enforced}" do
      ApplicationRecord.with_connection do |connection|
        if enforced
          connection.execute("ALTER TABLE employee_hr_tasks ENABLE ROW LEVEL SECURITY")
          connection.execute("ALTER TABLE employee_hr_tasks FORCE ROW LEVEL SECURITY")
        end

        w9_tables = CreateDigitalW9Tables.new
        signed_uploads = CreateEmployeeSignedFormUploads.new
        signed_upload_scans = CreateEmployeeSignedFormUploadScans.new
        # The corrects_election_id and W-9 foreign keys rely on employee_signed_form_uploads and its indexes.
        corrects = AddCorrectsElectionToEmployeeW4Elections.new
        # onboarding_form_requests references the W-9 invites, so it comes off first and goes back last.
        # Bulk W-9 sends reference the W-9 invites too: off first, back last.
        w9_sends = AddW9LinksToOnboardingFormSends.new
        w9_sends.suppress_messages { w9_sends.down }
        onboarding_requests = AddOnboardingFormRequestsAndW9Intake.new
        onboarding_requests.suppress_messages { onboarding_requests.down }
        w9_tables.suppress_messages { w9_tables.down }
        corrects.suppress_messages { corrects.down }
        signed_upload_scans.suppress_messages { signed_upload_scans.down }
        signed_uploads.suppress_messages { signed_uploads.down }
        migration = described_class.new
        migration.suppress_messages { migration.down }
        expect(described_class::TABLES).to all(satisfy { |table| !connection.table_exists?(table) })
        expect(connection.select_values(<<~SQL)).to be_empty
          SELECT proname FROM pg_proc WHERE pronamespace = current_schema()::regnamespace AND proname IN (
            'prevent_new_hire_report_submission_mutation', 'guard_new_hire_report_item_evidence', 'guard_completed_paper_i9_identity'
          )
        SQL
        migration.suppress_messages { migration.up }
        signed_uploads.suppress_messages { signed_uploads.up }
        signed_upload_scans.suppress_messages { signed_upload_scans.up }
        corrects.suppress_messages { corrects.up }
        w9_tables.suppress_messages { w9_tables.up }
        onboarding_requests.suppress_messages { onboarding_requests.up }
        w9_sends.suppress_messages { w9_sends.up }

        expect(DatabaseIntegrity.verify!(connection)).to be(true)
        statuses = RlsDatabase.table_status(connection).index_by { |row| row.fetch("table") }
        described_class::TABLES.each do |table|
          expect(statuses.fetch(table.to_s)).to include("policy" => true, "enabled" => enforced, "forced" => enforced)
        end
      end
    end
  end
end
