# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261215070000_create_external_workforce_cutoff_carry")

RSpec.describe CreateExternalWorkforceCutoffCarry do
  include_context "cutoff carry fixture"

  let(:tables) { %w[external_workforce_cutoff_carry_runs external_workforce_cutoff_carry_records] }
  let(:functions) { %w[protect_external_workforce_cutoff_carry_runs protect_external_workforce_cutoff_carry_records] }

  def migrate(direction)
    # The unique index on cutoff events is built concurrently, which a spec's wrapping transaction cannot run.
    migration = KioskPlainIndexMigration.wrap(described_class.new)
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
        # A ledger row can only name a pay period of its own company.
        tenant_key = connection.foreign_keys(:external_workforce_cutoff_carry_records).find { |key| key.name == "fk_ext_cutoff_carry_records_pay_period" }
        expect(tenant_key).to have_attributes(to_table: "pay_periods", column: %w[pay_period_id company_id], primary_key: %w[id company_id],
          on_delete: :restrict)
        expect(connection.foreign_keys(:external_workforce_cutoff_carry_records).map(&:column)).not_to include("pay_period_id")
        period_index = connection.indexes(:external_workforce_cutoff_carry_records).find { |index| index.name == "idx_ext_cutoff_carry_records_period" }
        expect(period_index).to have_attributes(columns: %w[pay_period_id company_id], where: "(pay_period_id IS NOT NULL)")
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
    other = aire_demo_company(name: "Other Carry Co", organization: organization)
    other_period = TenantScope.as_system(reason: "Fixture") do
      create(:pay_period, company: other, start_date: Date.new(2026, 12, 1), end_date: Date.new(2026, 12, 15), pay_date: Date.new(2026, 12, 20))
    end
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
      # Any update of a carried or skipped record is refused, even one that only touches its bookkeeping.
      skipped = ExternalWorkforceCutoffCarryRecord.find_by!(source_id: "403")
      [ [ carried, { attempts: 9 } ], [ carried, { last_run_id: carried.first_run_id } ], [ skipped, { reason_detail: "again" } ],
        [ skipped, { attempts: 9 } ] ].each do |row, changes|
        expect { ApplicationRecord.transaction(requires_new: true) { ExternalWorkforceCutoffCarryRecord.where(id: row.id).update_all(changes) } }
          .to raise_error(ActiveRecord::StatementInvalid, /cannot change/)
      end
      # An unresolved record may still resolve; nothing else about its source changes.
      pending = ExternalWorkforceCutoffCarryRecord.find_by!(source_id: "504")
      expect(pending).to be_unresolved
      expect(ExternalWorkforceCutoffCarryRecord.where(id: pending.id).update_all(attempts: 5)).to eq(1)
      # And it can only ever name a pay period of its own company.
      expect { ApplicationRecord.transaction(requires_new: true) { ExternalWorkforceCutoffCarryRecord.where(id: pending.id).update_all(pay_period_id: other_period.id) } }
        .to raise_error(ActiveRecord::InvalidForeignKey, /fk_ext_cutoff_carry_records_pay_period/)
      # A carried event cannot be removed from under its ledger row.
      expect { ApplicationRecord.transaction(requires_new: true) { ExternalWorkforceCutoffCarryRecord.where(id: carried.id).delete_all } }
        .to raise_error(ActiveRecord::StatementInvalid)
    end
  end
end
