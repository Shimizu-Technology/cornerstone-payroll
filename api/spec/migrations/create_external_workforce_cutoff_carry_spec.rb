# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261208080000_create_external_workforce_cutoff_carry")

RSpec.describe CreateExternalWorkforceCutoffCarry do
  include_context "cutoff carry fixture"

  let(:tables) { %w[external_workforce_cutoff_carry_runs external_workforce_cutoff_carry_records] }
  let(:functions) { %w[protect_external_workforce_cutoff_carry_runs protect_external_workforce_cutoff_carry_records] }

  def migrate(direction)
    migration = described_class.new
    migration.suppress_messages { migration.public_send(direction) }
  end

  def event_columns(connection)
    connection.columns(:timekeeping_cutoff_events).index_by(&:name)
  end

  [ false, true ].each do |enforced|
    it "reverses and reinstalls empty tables, provenance columns, guards and tenant policies with enforcement #{enforced}" do
      ApplicationRecord.with_connection do |connection|
        if enforced
          connection.execute("ALTER TABLE non_employee_checks ENABLE ROW LEVEL SECURITY")
          connection.execute("ALTER TABLE non_employee_checks FORCE ROW LEVEL SECURITY")
        end

        migrate(:down)
        tables.each { |table| expect(connection.table_exists?(table)).to be(false) }
        functions.each { |name| expect(connection.select_value("SELECT to_regprocedure('#{name}()')::text")).to be_nil }
        expect(event_columns(connection)).not_to include("external_actor_label", "external_carry_record_id")
        expect(event_columns(connection).fetch("actor_user_id").null).to be(false)

        migrate(:up)
        tables.each { |table| expect(connection.table_exists?(table)).to be(true) }
        expect(event_columns(connection)).to include("external_actor_label", "external_carry_record_id")
        expect(event_columns(connection).fetch("actor_user_id").null).to be(true)
        expect(connection.check_constraints(:timekeeping_cutoff_events).map(&:name)).to include("tk_cutoff_events_actor_check")
        ledger_index = connection.indexes(:external_workforce_cutoff_carry_records).find { |index| index.name == "idx_ext_cutoff_carry_records_source" }
        expect(ledger_index).to have_attributes(unique: true, columns: %w[company_id source_system record_type source_id])
        expect(DatabaseIntegrity.verify!(connection)).to be(true)
        status = RlsDatabase.table_status(connection).index_by { |row| row.fetch("table") }
        tables.each { |table| expect(status.fetch(table)).to include("policy" => true, "enabled" => enforced, "forced" => enforced) }
      end
    end
  end

  it "still requires a user for a native cutoff change but not for a carried one" do
    row = TenantScope.with_company(company.id) { TimekeepingCutoff.create!(company: company, pay_period: pay_period) }
    attrs = { company_id: company.id, timekeeping_cutoff_id: row.id, pay_period_id: pay_period.id, action: "change",
              previous_cutoff_at: policy_cutoff, cutoff_at: policy_cutoff + 1.hour, policy_cutoff_at: policy_cutoff, reason: "x",
              request_id: SecureRandom.uuid, notice_version: 1, created_at: Time.current }
    expect do
      ApplicationRecord.transaction(requires_new: true) do
        TenantScope.with_company(company.id) { TimekeepingCutoffEvent.insert_all!([ attrs ]) }
      end
    end.to raise_error(ActiveRecord::StatementInvalid, /tk_cutoff_events_actor_check/)
  end

  it "refuses to roll back once carry evidence exists, even with RLS forced and no company scope" do
    snapshot_id = import_verified_snapshot!(aire_cutoff_records, key: "aire-cutoff-migration", company: company, actor: org_admin)
    match_workers!
    carry(snapshot_id)

    ApplicationRecord.with_connection do |connection|
      # The run receipt's references are checked at commit; a rolled-back spec
      # transaction has none pending only after they are checked now.
      connection.execute("SET CONSTRAINTS ALL IMMEDIATE")
      tables.each do |table|
        connection.execute("ALTER TABLE #{table} ENABLE ROW LEVEL SECURITY")
        connection.execute("ALTER TABLE #{table} FORCE ROW LEVEL SECURITY")
      end
      expect do
        ApplicationRecord.transaction(requires_new: true) do
          connection.execute("RESET app.current_company_id")
          migrate(:down)
        end
      end.to raise_error(ActiveRecord::IrreversibleMigration, /evidence must be retained/)
      tables.each { |table| expect(connection.table_exists?(table)).to be(true) }
      expect(event_columns(connection)).to include("external_actor_label")
    end
  end

  it "keeps runs append-only and carried records immutable at the database" do
    snapshot_id = import_verified_snapshot!(aire_cutoff_records, key: "aire-cutoff-guards", company: company, actor: org_admin)
    match_workers!
    carry(snapshot_id)

    in_company do
      run = ExternalWorkforceCutoffCarryRun.sole
      expect { ApplicationRecord.transaction(requires_new: true) { ExternalWorkforceCutoffCarryRun.where(id: run.id).update_all(input_sha256: "0" * 64) } }
        .to raise_error(ActiveRecord::StatementInvalid, /append-only/)
      expect { ApplicationRecord.transaction(requires_new: true) { ExternalWorkforceCutoffCarryRecord.delete_all } }
        .to raise_error(ActiveRecord::StatementInvalid, /cannot be deleted/)

      carried = ExternalWorkforceCutoffCarryRecord.find_by!(source_id: "401")
      expect { ApplicationRecord.transaction(requires_new: true) { ExternalWorkforceCutoffCarryRecord.where(id: carried.id).update_all(reason_code: "changed") } }
        .to raise_error(ActiveRecord::StatementInvalid, /cannot change/)
      expect { ApplicationRecord.transaction(requires_new: true) { ExternalWorkforceCutoffCarryRecord.where(id: carried.id).update_all(payload_sha256: "1" * 64) } }
        .to raise_error(ActiveRecord::StatementInvalid, /immutable/)
      # An unresolved record may still resolve; nothing else about its source changes.
      pending = ExternalWorkforceCutoffCarryRecord.find_by!(source_id: "504")
      expect(pending).to be_unresolved
      expect(ExternalWorkforceCutoffCarryRecord.where(id: pending.id).update_all(attempts: 5)).to eq(1)
      # A carried event cannot be removed from under its ledger row.
      expect { ApplicationRecord.transaction(requires_new: true) { ExternalWorkforceCutoffCarryRecord.where(id: carried.id).delete_all } }
        .to raise_error(ActiveRecord::StatementInvalid)
    end
  end
end
