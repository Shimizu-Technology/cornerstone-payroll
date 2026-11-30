# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261130142000_create_hr_compliance_records")

RSpec.describe CreateHrComplianceRecords do
  [ false, true ].each do |enforced|
    it "rolls back and reinstalls the tables with enforcement #{enforced}" do
      ApplicationRecord.with_connection do |connection|
        if enforced
          connection.execute("ALTER TABLE employee_hr_tasks ENABLE ROW LEVEL SECURITY")
          connection.execute("ALTER TABLE employee_hr_tasks FORCE ROW LEVEL SECURITY")
        end

        migration = described_class.new
        migration.suppress_messages { migration.down }
        expect(described_class::TABLES).to all(satisfy { |table| !connection.table_exists?(table) })
        migration.suppress_messages { migration.up }

        expect(DatabaseIntegrity.verify!(connection)).to be(true)
        statuses = RlsDatabase.table_status(connection).index_by { |row| row.fetch("table") }
        described_class::TABLES.each do |table|
          expect(statuses.fetch(table.to_s)).to include("policy" => true, "enabled" => enforced, "forced" => enforced)
        end
      end
    end
  end
end
