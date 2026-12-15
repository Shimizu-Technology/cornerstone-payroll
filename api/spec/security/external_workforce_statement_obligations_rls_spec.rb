# frozen_string_literal: true

require "rails_helper"

RSpec.describe "External workforce statement & obligation RLS isolation", :rls, type: :model do
  include EnforcedRlsHelpers
  include ExternalWorkforceHistoryHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:company_a) { aire_demo_company(name: "Statement RLS A") }
  let!(:company_b) { aire_demo_company(name: "Statement RLS B") }
  let!(:admin_a) { create(:user, role: :org_admin, organization: company_a.organization, company: company_a) }
  let!(:employee_a) do
    TenantScope.as_system(reason: "Fixture") do
      create(:employee, company: company_a, first_name: "Ana", last_name: "Cruz", email: "ana@rls.test")
    end
  end
  let(:bundle_dir) { Dir.mktmpdir("ewh-p314-rls") }
  let(:tables) do
    %w[
      external_workforce_statement_imports
      external_workforce_statement_records
      external_workforce_payroll_obligations
    ]
  end

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    enforce_as_runtime_role!
  end

  after { FileUtils.remove_entry(bundle_dir) }

  it "registers all three statement/obligation tables as direct-protected RLS tables" do
    tables.each do |table|
      expect(RlsTables::RLS_PROTECTED_TABLES).to include(table)
      expect(RlsTables::RLS_PARENT_PROTECTED_TABLES).not_to have_key(table)
    end
  end

  it "isolates converted statements, obligations, and imports by company and enforces immutability and non-payable guards" do
    write_bundle(bundle_dir, records: [
      bundle_record("worker", aire_worker(11, first_name: "Ana", last_name: "Cruz", email: "ana@rls.test")),
      bundle_record("payroll_batch", aire_payroll_batch(101)),
      bundle_record("pay_document_delivery", aire_pay_document_delivery(201, user_id: 11)),
      bundle_record("pay_document_item", aire_pay_document_item(301, pay_document_delivery_id: 201)),
      bundle_record("payroll_settlement_case", aire_settlement_case(401, origin_payroll_batch_id: 101, source_user_id: 11))
    ])

    ids = TenantScope.with_company(company_a.id) do
      enable_phone_clock_for!(company_a, admin_a)
      imported = ExternalWorkforceHistory::SnapshotImporter.new.import!(
        company: company_a,
        reader: ExternalWorkforceHistory::BundleReader.new(bundle_dir),
        authorize: ->(_locked) { admin_a }
      )
      ExternalWorkforceHistory::StatementObligationConverter.new.convert!(
        company: company_a,
        snapshot_id: imported[:snapshot_id],
        authorize: ->(_locked) { admin_a }
      )

      imp = ExternalWorkforceStatementImport.sole
      stmt = ExternalWorkforceStatementRecord.find_by!(record_kind: "original_statement")
      obl = ExternalWorkforcePayrollObligation.sole

      # Immutability / append-only trigger checks under runtime role
      expect do
        ActiveRecord::Base.transaction(requires_new: true) { ExternalWorkforceStatementImport.where(id: imp.id).delete_all }
      end.to raise_error(ActiveRecord::StatementInvalid, /append-only/)

      expect do
        ActiveRecord::Base.transaction(requires_new: true) { ExternalWorkforceStatementRecord.where(id: stmt.id).delete_all }
      end.to raise_error(ActiveRecord::StatementInvalid, /retained evidence/)

      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          ExternalWorkforceStatementRecord.where(id: stmt.id).update_all(original_checksum: "0" * 64)
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /immutable/)

      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          ExternalWorkforcePayrollObligation.where(id: obl.id).update_all(payment_authority: true)
        end
      end.to raise_error(ActiveRecord::StatementInvalid)

      { import_id: imp.id, statement_id: stmt.id, obligation_id: obl.id, snapshot_id: imported[:snapshot_id] }
    end

    TenantScope.with_company(company_b.id) do
      expect(ExternalWorkforceStatementImport.where(id: ids[:import_id])).to be_empty
      expect(ExternalWorkforceStatementRecord.where(id: ids[:statement_id])).to be_empty
      expect(ExternalWorkforcePayrollObligation.where(id: ids[:obligation_id])).to be_empty
      expect(ExternalWorkforceStatementRecord.where(id: ids[:statement_id]).update_all(disposition: "excluded")).to eq(0)
      expect(ExternalWorkforcePayrollObligation.where(id: ids[:obligation_id]).update_all(disposition: "excluded")).to eq(0)
    end

    expect { ExternalWorkforceStatementImport.limit(1).load }
      .to raise_error(TenantScope::MissingContextError, /external_workforce_statement_imports/)
    expect { ExternalWorkforceStatementRecord.limit(1).load }
      .to raise_error(TenantScope::MissingContextError, /external_workforce_statement_records/)
    expect { ExternalWorkforcePayrollObligation.limit(1).load }
      .to raise_error(TenantScope::MissingContextError, /external_workforce_payroll_obligations/)
  end
end
