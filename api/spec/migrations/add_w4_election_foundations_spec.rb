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
      .to raise_error(ActiveRecord::IrreversibleMigration, /roll forward/)
    expect(EmployeeW4Election.connection.column_exists?(:employee_w4_elections, :received_on)).to be(true)
    expect(DatabaseIntegrity.verify!).to be(true)
  end
end

RSpec.describe AddW4ElectionFoundations do
  it "can't be rolled back once an original-source election carries the new W-4 data" do
    company = create(:company)
    employee = create(:employee, company: company)
    employee.employee_w4_elections.create!(company: company, effective_on: Date.new(2026, 3, 4), filing_status: "single", w4_form_version: 2026,
      w4_signed_on: Date.new(2026, 3, 1), received_on: Date.new(2026, 3, 4), receipt_method: "paper", source: "staff",
      withholding_exempt: true, exempt_tax_year: 2026, reason: "Synthetic exempt W-4")

    migration = described_class.new
    executed = []
    allow(migration).to receive(:execute).and_wrap_original { |original, sql, *rest| executed << sql; original.call(sql, *rest) }

    expect { ApplicationRecord.transaction(requires_new: true) { migration.down } }
      .to raise_error(ActiveRecord::IrreversibleMigration, /roll forward/)
    # The table is locked before the check, so a concurrent write can't slip in.
    expect(executed.index { |sql| sql.include?("LOCK TABLE employee_w4_elections IN ACCESS EXCLUSIVE MODE") }).to eq(1)
    expect(EmployeeW4Election.connection.column_exists?(:employee_w4_elections, :withholding_exempt)).to be(true)
    expect(DatabaseIntegrity.verify!).to be(true)
  end
end

RSpec.describe ValidateW4ElectionFoundations do
  it "waits a bounded time for each lock and retries on contention" do
    migration = described_class.new
    lock_timeouts = []
    attempts = Hash.new(0)
    allow(migration).to receive(:sleep)
    allow(migration).to receive(:validate_check_constraint).and_wrap_original do |original, *args, **options|
      lock_timeouts << ActiveRecord::Base.connection.select_value("SHOW lock_timeout")
      attempts[options[:name]] += 1
      raise ActiveRecord::LockWaitTimeout, "canceling statement due to lock timeout" if attempts[options[:name]] == 1

      original.call(*args, **options)
    end

    expect { migration.up }.not_to raise_error
    expect(attempts.values).to all(eq(2))
    expect(lock_timeouts.uniq).to eq([ described_class::LOCK_TIMEOUT ])
    expect(migration).to have_received(:sleep).exactly(described_class::CONSTRAINTS.size).times
  end

  it "gives up after its last attempt" do
    migration = described_class.new
    allow(migration).to receive(:sleep)
    allow(migration).to receive(:validate_check_constraint).and_raise(ActiveRecord::LockWaitTimeout)

    expect { migration.up }.to raise_error(ActiveRecord::LockWaitTimeout)
    expect(migration).to have_received(:validate_check_constraint).exactly(described_class::ATTEMPTS).times
  end
end
