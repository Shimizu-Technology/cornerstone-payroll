# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261130130000_create_company_module_switches")
require Rails.root.join("db/migrate/20261130131000_create_hr_tasks")
require Rails.root.join("db/migrate/20261130142000_create_hr_compliance_records")
require Rails.root.join("db/migrate/20261130170000_create_remittance_evidence")
require Rails.root.join("db/migrate/20261130140000_create_policies_and_credentials")
require Rails.root.join("db/migrate/20261202120000_add_w4_digital_module_switch_key")
require Rails.root.join("db/migrate/20261202140000_add_signed_form_uploads_module_switch_key")
require Rails.root.join("db/migrate/20261202140100_create_employee_signed_form_uploads")
require Rails.root.join("db/migrate/20261202160000_add_corrects_election_to_employee_w4_elections")
require Rails.root.join("db/migrate/20261202180000_add_w9_digital_module_switch_key")
require Rails.root.join("db/migrate/20261202180100_create_digital_w9_tables")
require Rails.root.join("db/migrate/20261203200000_add_w4_assisted_signing_module_switch_key")
require Rails.root.join("db/migrate/20261205140000_add_timekeeping_phone_clock_module_switch_key")
require Rails.root.join("db/migrate/20261205140100_create_timekeeping_phone_clock_tables")

RSpec.describe CreateCompanyModuleSwitches do
  [ false, true ].each do |enforced|
    it "installs the switch policy with enforcement #{enforced} to match the notification ledger" do
      ApplicationRecord.with_connection do |connection|
        if enforced
          connection.execute("ALTER TABLE portal_notification_events ENABLE ROW LEVEL SECURITY")
          connection.execute("ALTER TABLE portal_notification_events FORCE ROW LEVEL SECURITY")
        end

        signed_uploads = CreateEmployeeSignedFormUploads.new
        signed_uploads_key = AddSignedFormUploadsModuleSwitchKey.new
        w4_digital_key = AddW4DigitalModuleSwitchKey.new
        policies_and_credentials = CreatePoliciesAndCredentials.new
        remittance = CreateRemittanceEvidence.new
        compliance = CreateHrComplianceRecords.new
        hr_tasks = CreateHrTasks.new
        switches = described_class.new
        # The corrects_election_id foreign key relies on the same-worker index the uploads migration owns.
        corrects = AddCorrectsElectionToEmployeeW4Elections.new
        w9_tables = CreateDigitalW9Tables.new
        w9_digital_key = AddW9DigitalModuleSwitchKey.new
        w4_assisted_key = AddW4AssistedSigningModuleSwitchKey.new
        phone_clock_key = AddTimekeepingPhoneClockModuleSwitchKey.new
        phone_clock_tables = CreateTimekeepingPhoneClockTables.new
        phone_clock_tables.suppress_messages { phone_clock_tables.down }
        phone_clock_key.suppress_messages { phone_clock_key.down }
        w4_assisted_key.suppress_messages { w4_assisted_key.down }
        w9_tables.suppress_messages { w9_tables.down }
        w9_digital_key.suppress_messages { w9_digital_key.down }
        corrects.suppress_messages { corrects.down }
        signed_uploads.suppress_messages { signed_uploads.down }
        signed_uploads_key.suppress_messages { signed_uploads_key.down }
        w4_digital_key.suppress_messages { w4_digital_key.down }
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
        w4_digital_key.suppress_messages { w4_digital_key.up }
        signed_uploads_key.suppress_messages { signed_uploads_key.up }
        signed_uploads.suppress_messages { signed_uploads.up }
        corrects.suppress_messages { corrects.up }
        w9_digital_key.suppress_messages { w9_digital_key.up }
        w9_tables.suppress_messages { w9_tables.up }
        w4_assisted_key.suppress_messages { w4_assisted_key.up }
        phone_clock_key.suppress_messages { phone_clock_key.up }
        phone_clock_tables.suppress_messages { phone_clock_tables.up }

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

  it "adds and rolls back timekeeping.phone_clock without dropping concurrent module switch keys" do
    ApplicationRecord.transaction(requires_new: true) do
      ApplicationRecord.with_connection do |connection|
        phone_clock_key = AddTimekeepingPhoneClockModuleSwitchKey.new
        concurrent_key = "payroll.filing_corrections_and_notices"

        # Roll back phone clock key first, then simulate concurrent #904 key already present.
        phone_clock_key.suppress_messages { phone_clock_key.down }
        existing_keys = AddTimekeepingPhoneClockModuleSwitchKey::FALLBACK_PREVIOUS_KEYS + [ concurrent_key ]
        connection.remove_check_constraint(:company_module_switches, name: AddTimekeepingPhoneClockModuleSwitchKey::CONSTRAINT)
        connection.add_check_constraint(
          :company_module_switches,
          "key IN (#{existing_keys.map { |k| connection.quote(k) }.join(', ')})",
          name: AddTimekeepingPhoneClockModuleSwitchKey::CONSTRAINT
        )

        # Upgrade preserves the concurrent key alongside timekeeping.phone_clock.
        phone_clock_key.suppress_messages { phone_clock_key.up }
        after_up = connection.select_value(<<~SQL)
          SELECT pg_get_constraintdef(oid) FROM pg_constraint
          WHERE conrelid = 'company_module_switches'::regclass
            AND conname = 'company_module_switches_key_check'
        SQL
        expect(after_up).to include(concurrent_key, "timekeeping.phone_clock")

        # Rollback refuses if phone clock history exists.
        demo = create(:company, demo: true, payroll_environment: "live")
        actor = create(:user, company: demo, organization: demo.organization, role: "org_admin")
        TenantScope.with_company(demo.id) do
          ModuleSwitch.turn_on_for_demo!(demo, "timekeeping.phone_clock", actor: actor, expected_id: nil)
        end
        expect do
          ApplicationRecord.transaction(requires_new: true) do
            phone_clock_key.suppress_messages { phone_clock_key.down }
          end
        end.to raise_error(ActiveRecord::IrreversibleMigration, /Phone clock module history must be retained/)

        # Rollback with no phone clock rows removes only timekeeping.phone_clock and keeps the concurrent key.
        connection.execute("ALTER TABLE company_module_switches DISABLE TRIGGER company_module_switches_close_once")
        CompanyModuleSwitch.where(key: "timekeeping.phone_clock").delete_all
        connection.execute("ALTER TABLE company_module_switches ENABLE TRIGGER company_module_switches_close_once")

        phone_clock_key.suppress_messages { phone_clock_key.down }
        after_down = connection.select_value(<<~SQL)
          SELECT pg_get_constraintdef(oid) FROM pg_constraint
          WHERE conrelid = 'company_module_switches'::regclass
            AND conname = 'company_module_switches_key_check'
        SQL
        expect(after_down).to include(concurrent_key)
        expect(after_down).not_to include("timekeeping.phone_clock")
      end

      raise ActiveRecord::Rollback
    end
  end
end
