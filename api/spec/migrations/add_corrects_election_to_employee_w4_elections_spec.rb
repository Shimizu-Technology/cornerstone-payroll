# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261202160000_add_corrects_election_to_employee_w4_elections")
require Rails.root.join("db/migrate/20261202160100_validate_corrects_election_on_employee_w4_elections")

RSpec.describe AddCorrectsElectionToEmployeeW4Elections do
  let(:company) { create(:company) }
  let(:employee) { create(:employee, company: company) }

  def create_election(worker, **attrs)
    worker.employee_w4_elections.create!({
      company: worker.company,
      effective_on: Date.new(2026, 3, 4),
      filing_status: "single",
      w4_form_version: 2026,
      w4_signed_on: Date.new(2026, 3, 1),
      received_on: Date.new(2026, 3, 4),
      receipt_method: "paper",
      source: "paper",
      reason: "Synthetic W-4"
    }.merge(attrs))
  end

  def unvalidated(connection)
    connection.select_values(<<~SQL)
      SELECT conname FROM pg_constraint WHERE conrelid = 'employee_w4_elections'::regclass AND NOT convalidated ORDER BY conname
    SQL
  end

  it "adds the link NOT VALID, and the follow-up indexes and validates it" do
    ApplicationRecord.with_connection do |connection|
      described_class.new.down
      expect(connection.column_exists?(:employee_w4_elections, :corrects_election_id)).to be(false)

      described_class.new.up
      expect(connection.column_exists?(:employee_w4_elections, :corrects_election_id)).to be(true)
      expect(unvalidated(connection)).to match_array([ described_class::FOREIGN_KEY, described_class::CHECK ])
      expect(DatabaseIntegrity.verify!(connection)).to be(true)

      validation = ValidateCorrectsElectionOnEmployeeW4Elections.new
      # The follow-up names its constraints itself so a fresh retry process can run it alone.
      expect([ validation.class::FOREIGN_KEY, validation.class::CHECK ])
        .to eq([ described_class::FOREIGN_KEY, described_class::CHECK ])
      # CONCURRENTLY can't run inside the example's transaction; build the same index plainly.
      allow(validation).to receive(:execute).and_wrap_original do |original, sql, *rest|
        original.call(sql.sub("INDEX CONCURRENTLY", "INDEX"), *rest)
      end
      validation.up
      expect(unvalidated(connection)).to be_empty
      expect(connection.index_exists?(:employee_w4_elections, %i[company_id employee_id corrects_election_id],
        name: ValidateCorrectsElectionOnEmployeeW4Elections::INDEX)).to be(true)
    ensure
      EmployeeW4Election.reset_column_information
    end
  end

  it "leaves existing rows unlinked without an UPDATE the append-only trigger would refuse" do
    original = create_election(employee)

    expect(original.reload.corrects_election_id).to be_nil
    expect(DatabaseIntegrity.verify!).to be(true)
  end

  it "only links to an election of the same company and worker" do
    original = create_election(employee)
    other = create(:employee, company: company)

    linked = create_election(employee, corrects_election_id: original.id, reason: "Fixed a typo")
    expect(linked.reload.corrects_election_id).to eq(original.id)

    expect do
      EmployeeW4Election.transaction(requires_new: true) do
        other.employee_w4_elections.new(
          company: company, effective_on: Date.new(2026, 3, 4), filing_status: "single", w4_form_version: 2026,
          source: "staff", reason: "Wrong worker", corrects_election_id: original.id
        ).save!(validate: false)
      end
    end.to raise_error(ActiveRecord::InvalidForeignKey)
  end

  it "refuses a row that corrects itself" do
    election = create_election(employee)

    expect do
      EmployeeW4Election.transaction(requires_new: true) do
        ApplicationRecord.with_connection do |connection|
          connection.execute(<<~SQL)
            INSERT INTO employee_w4_elections
              (id, company_id, employee_id, corrects_election_id, effective_on, filing_status, source, reason, created_at, updated_at)
            VALUES (#{election.id + 1_000_000}, #{company.id}, #{employee.id}, #{election.id + 1_000_000}, '2026-03-04', 'single', 'staff', 'Self', now(), now())
          SQL
        end
      end
    end.to raise_error(ActiveRecord::StatementInvalid, /corrects_distinct_check|violates/)
  end

  it "can't be rolled back once a correction uses the link, and leaves the table unchanged" do
    original = create_election(employee)
    create_election(employee, corrects_election_id: original.id, reason: "Fixed a typo")

    expect { ApplicationRecord.transaction(requires_new: true) { described_class.new.down } }
      .to raise_error(ActiveRecord::IrreversibleMigration, /roll forward/)
    expect(EmployeeW4Election.connection.column_exists?(:employee_w4_elections, :corrects_election_id)).to be(true)
    expect(DatabaseIntegrity.verify!).to be(true)
  end
end
