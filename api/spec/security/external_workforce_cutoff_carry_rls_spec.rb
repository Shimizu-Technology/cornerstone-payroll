# frozen_string_literal: true

require "rails_helper"

RSpec.describe "External workforce cutoff carry RLS isolation", :rls, type: :model do
  include EnforcedRlsHelpers
  include_context "cutoff carry fixture"

  let(:connection) { ActiveRecord::Base.connection }
  let!(:other_company) { aire_demo_company(name: "Cutoff Carry RLS B", organization: organization) }
  let(:tables) { %w[external_workforce_cutoff_carry_runs external_workforce_cutoff_carry_records] }

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    enforce_as_runtime_role!
  end

  it "registers both carry tables as direct-protected" do
    tables.each do |table|
      expect(RlsTables::RLS_PROTECTED_TABLES).to include(table)
      expect(RlsTables::RLS_PARENT_PROTECTED_TABLES).not_to have_key(table)
    end
  end

  it "isolates runs, ledger rows and carried events by company and refuses writes into another company" do
    snapshot_id = import_verified_snapshot!(aire_cutoff_records, key: "aire-cutoff-rls", company: company, actor: org_admin)
    match_workers!
    ids = carry(snapshot_id).then do |result|
      in_company do
        { run: result[:run_id], record: ExternalWorkforceCutoffCarryRecord.find_by!(source_id: "401").id,
          event: TimekeepingCutoffEvent.first.id }
      end
    end

    TenantScope.with_company(other_company.id) do
      expect(ExternalWorkforceCutoffCarryRun.where(id: ids[:run])).to be_empty
      expect(ExternalWorkforceCutoffCarryRecord.where(id: ids[:record])).to be_empty
      expect(TimekeepingCutoffEvent.where(id: ids[:event])).to be_empty
      expect(ExternalWorkforceCutoffCarryRecord.where(id: ids[:record]).update_all(attempts: 9)).to eq(0)
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          ExternalWorkforceCutoffCarryRun.new(company_id: company.id, source_system: "aire", snapshot_id: snapshot_id,
            actor_user_id: org_admin.id, input_sha256: "0" * 64, created_at: Time.current).save!(validate: false)
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
    end

    expect { ExternalWorkforceCutoffCarryRun.limit(1).load }.to raise_error(TenantScope::MissingContextError, /external_workforce_cutoff_carry_runs/)
    expect { ExternalWorkforceCutoffCarryRecord.limit(1).load }.to raise_error(TenantScope::MissingContextError, /external_workforce_cutoff_carry_records/)
  end

  it "carries only into the signed-in company's pay periods and cannot be run from another company's scope" do
    snapshot_id = import_verified_snapshot!(aire_cutoff_records, key: "aire-cutoff-cross", company: company, actor: org_admin)
    match_workers!

    expect do
      TenantScope.with_company(other_company.id) do
        ExternalWorkforceHistory::CutoffCarry.new(company: other_company, snapshot_id: snapshot_id, authorize: ->(_locked) { org_admin }).preview
      end
    end.to raise_error(ExternalWorkforceHistory::Error) { |error| expect(error.code).to eq("module_switched_off").or eq("snapshot_not_found") }
    expect(in_company { ExternalWorkforceCutoffCarryRecord.count }).to eq(0)
  end
end
