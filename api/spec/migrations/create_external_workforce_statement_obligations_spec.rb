# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261215080000_create_external_workforce_statement_obligations")

RSpec.describe CreateExternalWorkforceStatementObligations do
  include ExternalWorkforceHistoryHelpers

  let(:tables) do
    %w[
      external_workforce_statement_imports
      external_workforce_statement_records
      external_workforce_payroll_obligations
    ]
  end
  let(:functions) do
    %w[
      protect_external_workforce_statement_imports
      protect_external_workforce_statement_records
      protect_external_workforce_payroll_obligations
    ]
  end

  def migrate(direction)
    migration = described_class.new
    migration.suppress_messages { migration.public_send(direction) }
  end

  [ false, true ].each do |enforced|
    it "reverses and reinstalls tables, idempotency indexes, non-payable checks, guards and RLS with enforcement #{enforced}" do
      ApplicationRecord.with_connection do |connection|
        if enforced
          connection.execute("ALTER TABLE non_employee_checks ENABLE ROW LEVEL SECURITY")
          connection.execute("ALTER TABLE non_employee_checks FORCE ROW LEVEL SECURITY")
        end

        migrate(:down)
        tables.each { |table| expect(connection.table_exists?(table)).to be(false) }
        functions.each { |name| expect(connection.select_value("SELECT to_regprocedure('#{name}()')::text")).to be_nil }

        migrate(:up)
        tables.each { |table| expect(connection.table_exists?(table)).to be(true) }

        stmt_idx = connection.indexes(:external_workforce_statement_records)
          .find { |idx| idx.name == "idx_ext_wf_stmt_records_idempotency" }
        expect(stmt_idx).to have_attributes(unique: true, columns: %w[company_id source_system record_kind source_record_id])

        obl_idx = connection.indexes(:external_workforce_payroll_obligations)
          .find { |idx| idx.name == "idx_ext_wf_obligations_idempotency" }
        expect(obl_idx).to have_attributes(unique: true, columns: %w[company_id source_system source_record_id])

        expect(connection.check_constraints(:external_workforce_statement_imports).map(&:name))
          .to include("ext_wf_stmt_imports_no_pay_authority_check")
        expect(connection.check_constraints(:external_workforce_statement_records).map(&:name))
          .to include("ext_wf_stmt_records_no_pay_authority_check", "ext_wf_stmt_records_read_only_check",
            "ext_wf_stmt_records_mismatch_consistency_check")
        expect(connection.check_constraints(:external_workforce_payroll_obligations).map(&:name))
          .to include("ext_wf_obligations_no_pay_authority_check", "ext_wf_obligations_read_only_check",
            "ext_wf_obligations_mismatch_consistency_check")

        expect(DatabaseIntegrity.verify!(connection)).to be(true)
        # Every foreign key to existing tables must end validated (convalidated = true)
        tables.each do |table|
          unvalidated = connection.select_values(<<~SQL.squish)
            SELECT conname FROM pg_constraint
            WHERE conrelid = #{connection.quote(table)}::regclass AND contype = 'f' AND NOT convalidated
          SQL
          expect(unvalidated).to be_empty
        end
        # Rerun-safe idempotency under disable_ddl_transaction!
        expect { migrate(:up) }.not_to raise_error
        status = RlsDatabase.table_status(connection).index_by { |row| row.fetch("table") }
        tables.each do |table|
          expect(status.fetch(table)).to include("policy" => true, "enabled" => enforced, "forced" => enforced)
        end
      end
    end
  end

  it "refuses rollback once converted statement/obligation evidence exists, even under forced RLS" do
    company = aire_demo_company
    admin = create(:user, role: :org_admin, organization: company.organization, company: company)
    Dir.mktmpdir("ewh-p314-migration") do |dir|
      write_bundle(dir, records: [
        bundle_record("worker", aire_worker(11, first_name: "Ana", last_name: "Cruz")),
        bundle_record("payroll_batch", aire_payroll_batch(101))
      ])
      TenantScope.with_company(company.id) do
        enable_phone_clock_for!(company, admin)
        imported = ExternalWorkforceHistory::SnapshotImporter.new.import!(
          company: company,
          reader: ExternalWorkforceHistory::BundleReader.new(dir),
          authorize: ->(_locked) { admin }
        )
        ExternalWorkforceHistory::StatementObligationConverter.new.convert!(
          company: company,
          snapshot_id: imported[:snapshot_id],
          authorize: ->(_locked) { admin }
        )
      end
    end

    ApplicationRecord.with_connection do |connection|
      tables.each do |table|
        connection.execute("ALTER TABLE #{table} ENABLE ROW LEVEL SECURITY")
        connection.execute("ALTER TABLE #{table} FORCE ROW LEVEL SECURITY")
      end
      expect do
        ApplicationRecord.transaction(requires_new: true) do
          connection.execute("RESET app.current_company_id")
          migrate(:down)
        end
      end.to raise_error(ActiveRecord::IrreversibleMigration, /statement and obligation evidence must be retained/)
      tables.each { |table| expect(connection.table_exists?(table)).to be(true) }
    end
  end
end
