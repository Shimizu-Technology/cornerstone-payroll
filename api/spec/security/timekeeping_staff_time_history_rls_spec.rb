# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Timekeeping staff time history RLS isolation", :rls, type: :model do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:organization_a) { create(:organization) }
  let!(:company_a) { demo_company_for(organization_a, "sth-rls-a") }
  let!(:company_b) { demo_company_for(create(:organization), "sth-rls-b") }
  let!(:admin_a) { create(:user, role: :org_admin, organization: organization_a, company: company_a) }
  let!(:admin_b) { create(:user, role: :org_admin, organization: company_b.organization, company: company_b) }
  let(:tables) do
    %w[timekeeping_history_imports timekeeping_history_entry_revisions timekeeping_history_exports
       timekeeping_history_practice_references timekeeping_history_reconciliation_items]
  end

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    refresh_practice_choices!(company_a)
    refresh_practice_choices!(company_b)
    enforce_as_runtime_role!
  end

  def export_for(export_id)
    chunk = history_chunk(export_id, 0,
      entries: [ history_entry(1, "client_id" => 77, "tax_return_id" => 700) ],
      exports: [ { "public_id" => "exp-#{export_id}", "export_type" => "payroll_hours_pdf", "checksum" => "c" * 64, "state" => "active",
                   "start_date" => "2026-03-01", "end_date" => "2026-03-15", "generated_at" => "2026-03-16T00:00:00Z", "entry_ids" => [ 1 ] } ],
      practice_references: [ { "kind" => "tax_return", "id" => 700, "entry_id" => 1 } ])
    history_export([ chunk ], export_id: export_id)
  end

  it "registers every history table as direct-protected in RlsTables" do
    tables.each do |table|
      expect(RlsTables::RLS_PROTECTED_TABLES).to include(table)
      expect(RlsTables::RLS_PARENT_PROTECTED_TABLES).not_to have_key(table)
    end
  end

  it "isolates the imported history by company and keeps its evidence append-only under the runtime role" do
    import_a = import_history!(company_a, admin_a, *export_for("rls-a"))
    import_history!(company_b, admin_b, *export_for("rls-b"))

    TenantScope.with_company(company_a.id) do
      expect(TimekeepingHistoryImport.pluck(:id)).to eq([ import_a.id ])
      tables.each { |table| expect(connection.select_value("SELECT COUNT(*) FROM #{table} WHERE company_id <> #{company_a.id}")).to eq(0) }
      revision_id = TimekeepingHistoryEntryRevision.sole.id
      export_id = TimekeepingHistoryExport.sole.id
      reference_id = TimekeepingHistoryPracticeReference.sole.id
      item_id = TimekeepingHistoryReconciliationItem.find_by!(kind: "unmapped_client").id

      statements = {
        "UPDATE timekeeping_history_entry_revisions SET recorded_minutes = 1 WHERE id = #{revision_id}" => /append-only/,
        "DELETE FROM timekeeping_history_entry_revisions WHERE id = #{revision_id}" => /append-only/,
        "UPDATE timekeeping_history_exports SET state = 'stale' WHERE id = #{export_id}" => /append-only/,
        "DELETE FROM timekeeping_history_practice_references WHERE id = #{reference_id}" => /append-only/,
        "DELETE FROM timekeeping_history_imports WHERE id = #{import_a.id}" => /cannot be deleted/,
        "UPDATE timekeeping_history_imports SET manifest = '{}' WHERE id = #{import_a.id}" => /identity is immutable/,
        "UPDATE timekeeping_history_imports SET next_chunk = 0 WHERE id = #{import_a.id}" => /only moves forward/,
        "UPDATE timekeeping_history_imports SET status = 'in_progress', completed_at = NULL WHERE id = #{import_a.id}" => /cannot be reopened/,
        "UPDATE timekeeping_history_imports SET failed_attempts = 3 WHERE id = #{import_a.id}" => /frozen/,
        "UPDATE timekeeping_history_imports SET range_end = '2027-01-01' WHERE id = #{import_a.id}" => /identity is immutable/,
        "UPDATE timekeeping_history_imports SET started_by_user_id = #{admin_b.id} WHERE id = #{import_a.id}" => /identity is immutable/,
        "DELETE FROM timekeeping_history_reconciliation_items WHERE id = #{item_id}" => /cannot be deleted/,
        "UPDATE timekeeping_history_reconciliation_items SET subject_key = 'x' WHERE id = #{item_id}" => /identity is immutable/
      }
      statements.each do |sql, message|
        expect { ActiveRecord::Base.transaction(requires_new: true) { connection.execute(sql) } }
          .to raise_error(ActiveRecord::StatementInvalid, message)
      end
    end

    TenantScope.with_company(company_b.id) do
      expect(TimekeepingHistoryImport.where(id: import_a.id).count).to eq(0)
      expect(TimekeepingHistoryEntryRevision.where(company_id: company_a.id).count).to eq(0)
      expect(TimekeepingHistoryReconciliationItem.where(company_id: company_a.id).update_all(status: "cleared")).to eq(0)
      expect(Timekeeping::StaffTimeHistory::Presenter.new(company: company_b).entry(1)["revisions"].map { |row| row["id"].to_i })
        .to eq(TimekeepingHistoryEntryRevision.where(company_id: company_b.id).pluck(:id))
    end

    {
      TimekeepingHistoryImport => "timekeeping_history_imports",
      TimekeepingHistoryEntryRevision => "timekeeping_history_entry_revisions",
      TimekeepingHistoryExport => "timekeeping_history_exports",
      TimekeepingHistoryPracticeReference => "timekeeping_history_practice_references",
      TimekeepingHistoryReconciliationItem => "timekeeping_history_reconciliation_items"
    }.each do |model, table|
      expect { model.limit(1).load }.to raise_error(TenantScope::MissingContextError, /#{table}/)
    end
  end
end
