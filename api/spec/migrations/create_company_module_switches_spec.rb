# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261130130000_create_company_module_switches")

RSpec.describe CreateCompanyModuleSwitches do
  [ false, true ].each do |enforced|
    it "installs the switch policy with enforcement #{enforced} to match the notification ledger" do
      ApplicationRecord.with_connection do |connection|
        if enforced
          connection.execute("ALTER TABLE portal_notification_events ENABLE ROW LEVEL SECURITY")
          connection.execute("ALTER TABLE portal_notification_events FORCE ROW LEVEL SECURITY")
        end

        described_class.new.down
        described_class.new.up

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
