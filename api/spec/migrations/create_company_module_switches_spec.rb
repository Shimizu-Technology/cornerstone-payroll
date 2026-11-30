# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261130130000_create_company_module_switches")
require Rails.root.join("db/migrate/20261130131000_create_hr_tasks")
require Rails.root.join("db/migrate/20261130142000_create_hr_compliance_records")
require Rails.root.join("db/migrate/20261130170000_create_remittance_evidence")
require Rails.root.join("db/migrate/20261130140000_create_policies_and_credentials")

RSpec.describe CreateCompanyModuleSwitches do
  [ false, true ].each do |enforced|
    it "installs the switch policy with enforcement #{enforced} to match the notification ledger" do
      ApplicationRecord.with_connection do |connection|
        if enforced
          connection.execute("ALTER TABLE portal_notification_events ENABLE ROW LEVEL SECURITY")
          connection.execute("ALTER TABLE portal_notification_events FORCE ROW LEVEL SECURITY")
        end

        policies_and_credentials = CreatePoliciesAndCredentials.new
        remittance = CreateRemittanceEvidence.new
        compliance = CreateHrComplianceRecords.new
        hr_tasks = CreateHrTasks.new
        switches = described_class.new
        policies_and_credentials.suppress_messages { policies_and_credentials.down }
        compliance.suppress_messages { compliance.down }
        remittance.suppress_messages { remittance.down }
        hr_tasks.suppress_messages { hr_tasks.down }
        switches.suppress_messages do
          switches.down
          switches.up
        end
        hr_tasks.suppress_messages { hr_tasks.up }
        compliance.suppress_messages { compliance.up }
        remittance.suppress_messages { remittance.up }
        policies_and_credentials.suppress_messages { policies_and_credentials.up }

        expect(DatabaseIntegrity.verify!(connection)).to be(true)
        expect(RlsDatabase.table_status(connection).find { |row| row.fetch("table") == "company_module_switches" })
          .to include("policy" => true, "enabled" => enforced, "forced" => enforced)
      end
    end
  end

  it "rejects truncation of module activation history" do
    expect do
      ApplicationRecord.transaction(requires_new: true) do
        ApplicationRecord.with_connection { |connection| connection.execute("TRUNCATE company_module_switches CASCADE") }
      end
    end.to raise_error(ActiveRecord::StatementInvalid, /Company module switch history must be retained/)
  end
end
