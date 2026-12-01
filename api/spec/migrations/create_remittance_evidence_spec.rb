# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261130170000_create_remittance_evidence")

RSpec.describe CreateRemittanceEvidence do
  [ false, true ].each do |enforced|
    it "reverses and reinstalls the evidence tables, guards and tenant policies with enforcement #{enforced}" do
      ApplicationRecord.with_connection do |connection|
        if enforced
          connection.execute("ALTER TABLE non_employee_checks ENABLE ROW LEVEL SECURITY")
          connection.execute("ALTER TABLE non_employee_checks FORCE ROW LEVEL SECURITY")
        end

        described_class.new.down
        expect(described_class::TABLES).to all(satisfy { |table| !connection.table_exists?(table) })
        described_class.new.up
        expect(DatabaseIntegrity.verify!(connection)).to be(true)
        status = RlsDatabase.table_status(connection).index_by { |row| row.fetch("table").to_sym }
        described_class::TABLES.each do |table|
          expect(status.fetch(table)).to include("policy" => true, "enabled" => enforced, "forced" => enforced)
        end
      end
    end
  end

  it "rejects truncating any evidence table" do
    described_class::TABLES.each do |table|
      expect do
        ApplicationRecord.transaction(requires_new: true) do
          ApplicationRecord.with_connection { |connection| connection.execute("TRUNCATE #{table} CASCADE") }
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /must be retained/)
    end
  end
end
