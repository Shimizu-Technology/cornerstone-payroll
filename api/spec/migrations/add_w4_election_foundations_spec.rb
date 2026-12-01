# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261202010000_add_w4_election_foundations")
require Rails.root.join("db/migrate/20261202010100_validate_w4_election_foundations")

RSpec.describe AddW4ElectionFoundations do
  def unvalidated(connection)
    connection.select_values(<<~SQL)
      SELECT conname FROM pg_constraint WHERE conrelid = 'employee_w4_elections'::regclass AND NOT convalidated ORDER BY conname
    SQL
  end

  it "adds its constraints NOT VALID so the exclusive lock is brief, and the follow-up validates existing rows" do
    ApplicationRecord.with_connection do |connection|
      described_class.new.down
      described_class.new.up

      creator_fk = connection.foreign_keys(:employee_w4_elections).find { |key| key.column == "created_by_id" }
      expect(creator_fk.on_delete).to eq(:restrict)
      expect(unvalidated(connection)).to match_array(described_class::CONSTRAINTS.keys + [ described_class::SOURCE_CONSTRAINT, creator_fk.name ])
      expect(DatabaseIntegrity.verify!(connection)).to be(true)

      ValidateW4ElectionFoundations.new.up
      expect(unvalidated(connection)).to be_empty
    ensure
      EmployeeW4Election.reset_column_information
    end
  end

  it "can't be rolled back once a new-source election exists, and leaves the table unchanged" do
    company = create(:company)
    employee = create(:employee, company: company)
    employee.employee_w4_elections.create!(company: company, effective_on: Date.new(2026, 3, 4), filing_status: "single", w4_form_version: 2026,
      w4_signed_on: Date.new(2026, 3, 1), received_on: Date.new(2026, 3, 4), receipt_method: "paper", source: "paper", reason: "Synthetic W-4")

    expect { ApplicationRecord.transaction(requires_new: true) { described_class.new.down } }
      .to raise_error(ActiveRecord::StatementInvalid, /employee_w4_elections_source_check/)
    expect(EmployeeW4Election.connection.column_exists?(:employee_w4_elections, :received_on)).to be(true)
    expect(DatabaseIntegrity.verify!).to be(true)
  end
end
