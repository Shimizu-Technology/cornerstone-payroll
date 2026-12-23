# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261130131000_create_hr_tasks")
require Rails.root.join("db/migrate/20261130142000_create_hr_compliance_records")
require Rails.root.join("db/migrate/20261202140100_create_employee_signed_form_uploads")
require Rails.root.join("db/migrate/20261206220000_create_employee_signed_form_upload_scans")
require Rails.root.join("db/migrate/20261202160000_add_corrects_election_to_employee_w4_elections")
require Rails.root.join("db/migrate/20261202180100_create_digital_w9_tables")
require Rails.root.join("db/migrate/20261220130000_add_onboarding_form_requests_and_w9_intake")
require Rails.root.join("db/migrate/20261222120000_add_w9_links_to_onboarding_form_sends")

RSpec.describe CreateHrTasks do
  [ false, true ].each do |enforced|
    it "rolls back and reinstalls the HR task tables with enforcement #{enforced}" do
      ApplicationRecord.with_connection do |connection|
        if enforced
          connection.execute("ALTER TABLE company_module_switches ENABLE ROW LEVEL SECURITY")
          connection.execute("ALTER TABLE company_module_switches FORCE ROW LEVEL SECURITY")
        else
          connection.execute("ALTER TABLE company_module_switches DISABLE ROW LEVEL SECURITY")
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
        compliance = CreateHrComplianceRecords.new
        compliance.suppress_messages { compliance.down }
        migration = described_class.new
        migration.suppress_messages { migration.down }
        expect(described_class::TABLES).to all(satisfy { |table| !connection.table_exists?(table) })
        expect(connection.select_value("SELECT to_regprocedure('protect_employee_hr_task_identity()')::text")).to be_nil
        expect(connection.select_value("SELECT to_regprocedure('protect_employee_hr_task_event()')::text")).to be_nil
        migration.suppress_messages { migration.up }
        compliance.suppress_messages { compliance.up }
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

  it "rejects direct SQL changes to task identity and task history" do
    company = create(:company)
    actor = create(:user, company: company)
    switch = ModuleSwitch.turn_on!(company, "hr.checklists", actor: actor, expected_id: nil)
    employee = create(:employee, company: company)
    task = HrTaskWriter.seed!(employee: employee, task_key: "onboarding_paperwork", source_type: "employee_created",
      source_id: employee.id, module_switch_id: switch.id)
    event = task.events.sole
    statements = {
      "UPDATE employee_hr_tasks SET source_id = source_id + 1 WHERE id = #{task.id}" => /HR task identity is immutable/,
      "UPDATE employee_hr_task_events SET note = 'Changed' WHERE id = #{event.id}" => /HR task history is append-only/,
      "DELETE FROM employee_hr_task_events WHERE id = #{event.id}" => /HR task history is append-only/,
      "TRUNCATE employee_hr_task_events" => /HR task history is append-only/,
      "TRUNCATE employee_hr_tasks CASCADE" => /HR task history is append-only/
    }
    statements.each do |sql, message|
      expect do
        ApplicationRecord.transaction(requires_new: true) do
          ApplicationRecord.with_connection { |connection| connection.execute(sql) }
        end
      end.to raise_error(ActiveRecord::StatementInvalid, message)
    end
    expect(task.reload.source_id).to eq(employee.id)
    expect(task.events.sole).to have_attributes(status: "open", note: nil)
  end
end
