# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261130142000_create_hr_compliance_records")
require Rails.root.join("db/migrate/20261202140100_create_employee_signed_form_uploads")
require Rails.root.join("db/migrate/20261202160000_add_corrects_election_to_employee_w4_elections")

RSpec.describe CreateHrComplianceRecords do
  [ false, true ].each do |enforced|
    it "rolls back and reinstalls the tables with enforcement #{enforced}" do
      ApplicationRecord.with_connection do |connection|
        if enforced
          connection.execute("ALTER TABLE employee_hr_tasks ENABLE ROW LEVEL SECURITY")
          connection.execute("ALTER TABLE employee_hr_tasks FORCE ROW LEVEL SECURITY")
        end

        signed_uploads = CreateEmployeeSignedFormUploads.new
        # The corrects_election_id foreign key relies on the same-worker index the uploads migration owns.
        corrects = AddCorrectsElectionToEmployeeW4Elections.new
        corrects.suppress_messages { corrects.down }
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
        corrects.suppress_messages { corrects.up }

        expect(DatabaseIntegrity.verify!(connection)).to be(true)
        statuses = RlsDatabase.table_status(connection).index_by { |row| row.fetch("table") }
        described_class::TABLES.each do |table|
          expect(statuses.fetch(table.to_s)).to include("policy" => true, "enabled" => enforced, "forced" => enforced)
        end
      end
    end
  end
end
