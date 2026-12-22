# frozen_string_literal: true

require "rails_helper"

# Bulk changes to Tax returns are rows in tax_return_bulk_runs: an isolated
# Tax table, proven under the real non-owner payroll_app role. Staff see only
# their own organization's runs, Payroll scopes see none, and the row's
# checks keep its counts honest.
RSpec.describe "Tax return bulk runs database guards", :rls do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:org_a) { create(:organization) }
  let!(:org_b) { create(:organization) }
  let!(:company_a) { create(:company, organization: org_a) }
  let!(:staff_a) { create(:user, organization: org_a, company: nil, role: :tax_only) }
  let!(:staff_b) { create(:user, organization: org_b, company: nil, role: :tax_only) }

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    RlsDatabase.reset_isolated_runtime_cache!
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  def refused(pattern)
    expect { connection.transaction(requires_new: true) { yield } }.to raise_error(ActiveRecord::StatementInvalid, pattern)
  end

  def run!(organization, user, **attributes)
    TenantScope.with_tax_staff(organization.id) do
      TaxReturnBulkRun.create!(organization: organization, requested_by: user, bulk_action: "set_priority",
        value: "high", selection: "ids", return_ids: [ 1, 2 ], total: 2, **attributes)
    end
  end

  it "registers tax_return_bulk_runs with forced Tax RLS" do
    expect(RlsTables::RLS_TAX_PROTECTED_TABLES).to include("tax_return_bulk_runs")
    status = RlsDatabase.isolated_table_status(connection).find { |row| row["table"] == "tax_return_bulk_runs" }
    expect(status).to include("installed" => true, "enabled" => true, "forced" => true, "policy" => true)
    expect(RlsDatabase.isolated_runtime_failures(connection)).to eq([])
    expect(DatabaseIntegrity.snapshot_sql(connection)).to include(TaxReturnBulkRunGuards.organization_trigger_name)
    expect(DatabaseIntegrity.verify!(connection)).to be(true)
  end

  def move_to_org_b!(run)
    connection.execute(<<~SQL)
      UPDATE tax_return_bulk_runs SET organization_id = #{org_b.id}, requested_by_id = #{staff_b.id} WHERE id = #{run.id}
    SQL
  end

  it "pins a run to its organization, even for the Tax system scope moving it with its requester" do
    run = run!(org_a, staff_a)
    TenantScope.as_tax_system(reason: "Prove a bulk run can't change organization", actor: "spec") do
      refused(/rows never move to another organization/) { move_to_org_b!(run) }
    end
    expect(TenantScope.with_tax_staff(org_a.id) { TaxReturnBulkRun.find(run.id).organization_id }).to eq(org_a.id)
  end

  it "keeps the counts, status and size inside their limits" do
    run = run!(org_a, staff_a)
    TenantScope.with_tax_staff(org_a.id) do
      refused(/tax_return_bulk_runs_counts_check/) { run.update_columns(processed: 2, changed_count: 1) }
      refused(/tax_return_bulk_runs_finished_check/) { run.update_columns(status: "done") }
      refused(/tax_return_bulk_runs_return_ids_check/) { run.update_columns(total: 3) }
      refused(/tax_return_bulk_runs_public_id_check/) { run.update_columns(public_id: "not-a-token") }
      # A running run always carries its worker's claim and heartbeat.
      refused(/tax_return_bulk_runs_running_claim_check/) { run.update_columns(status: "running") }
      refused(/tax_return_bulk_runs_claim_token_check/) { run.update_columns(claim_token: "nope") }
    end
  end

  it "allows one unfinished run per person and organization" do
    run!(org_a, staff_a)
    expect { connection.transaction(requires_new: true) { run!(org_a, staff_a) } }
      .to raise_error(ActiveRecord::RecordNotUnique, /one_active_per_requester/)
    TenantScope.with_tax_staff(org_a.id) do
      TaxReturnBulkRun.where(organization_id: org_a.id).update_all(status: "done", finished_at: Time.current)
    end
    expect { run!(org_a, staff_a) }.not_to raise_error
  end

    context "under the runtime role" do
    before { enforce_as_runtime_role! }

    it "pins a run to its organization under the runtime role too" do
      run = run!(org_a, staff_a)
      TenantScope.as_tax_system(reason: "Prove a bulk run can't change organization", actor: "spec") do
        refused(/rows never move to another organization/) { move_to_org_b!(run) }
      end
    end

    it "shows each organization only its own runs, and Payroll scopes none" do
      run = run!(org_a, staff_a)
      expect(TenantScope.with_tax_staff(org_a.id) { TaxReturnBulkRun.where(id: run.id).count }).to eq(1)
      expect(TenantScope.with_tax_staff(org_b.id) { TaxReturnBulkRun.where(id: run.id).count }).to eq(0)
      expect(TenantScope.with_company(company_a.id) { TaxReturnBulkRun.where(id: run.id).count }).to eq(0)
      TenantScope.with_tax_staff(org_b.id) do
        refused(/row-level security|violates row-level security/) do
          connection.execute(<<~SQL)
            INSERT INTO tax_return_bulk_runs (organization_id, requested_by_id, public_id, bulk_action, selection, return_ids, total, created_at, updated_at)
            VALUES (#{org_a.id}, #{staff_a.id}, '#{SecureRandom.hex(16)}', 'set_priority', 'ids', ARRAY[1]::bigint[], 1, now(), now())
          SQL
        end
      end
    end
  end
end
