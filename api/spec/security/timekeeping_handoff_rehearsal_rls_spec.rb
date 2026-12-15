# frozen_string_literal: true

require "rails_helper"

# p3.17 (#890): clock handoff rehearsals and per-item verdicts belong strictly
# to one company under FORCE RLS and NOBYPASSRLS.
RSpec.describe "Timekeeping handoff rehearsal RLS isolation", :rls, type: :model do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let(:tables) { %w[timekeeping_handoff_rehearsals timekeeping_handoff_rehearsal_items] }
  let!(:company_a) { create(:company, demo: true, payroll_environment: "live", name: "Handoff RLS A") }
  let!(:company_b) { create(:company, demo: true, payroll_environment: "live", name: "Handoff RLS B") }
  let!(:admin_a) { create(:user, role: :org_admin, organization: company_a.organization, company: company_a) }
  let(:checksum) { "c" * 64 }
  let(:clearance) { "d" * 64 }

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    enforce_as_runtime_role!
  end

  it "registers both tables as direct-protected RLS tables" do
    tables.each do |table|
      expect(RlsTables::RLS_PROTECTED_TABLES).to include(table)
      expect(RlsTables::RLS_PARENT_PROTECTED_TABLES).not_to have_key(table)
    end
  end

  it "isolates rehearsals and items by company and enforces append-only history for the runtime role" do
    ids = TenantScope.with_company(company_a.id) do
      rehearsal = TimekeepingHandoffRehearsal.create!(
        company_id: company_a.id,
        actor_user: admin_a,
        request_id: SecureRandom.uuid,
        mode: "readiness_check",
        rehearsal_only: true,
        disburses_money: false,
        native_effective_on: Date.new(2026, 12, 16),
        fence_generation: 0,
        outcome: "cleared",
        blocking_count: 0,
        blocking_codes: [],
        inventory_checksum: checksum,
        clearance_digest: clearance,
        check_results: {},
        summary: {},
        reason: "Tenant A check",
        created_at: Time.current
      )
      item = TimekeepingHandoffRehearsalItem.create!(
        company_id: company_a.id,
        rehearsal: rehearsal,
        check_code: "precreated_draft",
        item_key: "precreated_draft:101",
        source_record_type: "PayPeriod",
        source_record_id: "101",
        status: "pinned",
        blocking: false,
        disposition: "pinned_to_native_timekeeping",
        paying_path: "native_next_regular",
        paying_path_count: 1,
        evidence_checksum: checksum,
        details: {},
        created_at: Time.current
      )
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          TimekeepingHandoffRehearsalItem.where(id: item.id).delete_all
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /append-only/)
      { rehearsal: rehearsal.id, item: item.id }
    end

    TenantScope.with_company(company_b.id) do
      expect(TimekeepingHandoffRehearsal.where(id: ids[:rehearsal])).to be_empty
      expect(TimekeepingHandoffRehearsalItem.where(id: ids[:item])).to be_empty
      expect(TimekeepingHandoffRehearsal.where(id: ids[:rehearsal]).update_all(reason: "Steal")).to eq(0)
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          TimekeepingHandoffRehearsal.create!(
            company_id: company_a.id,
            actor_user: admin_a,
            request_id: SecureRandom.uuid,
            mode: "readiness_check",
            rehearsal_only: true,
            disburses_money: false,
            native_effective_on: Date.new(2026, 12, 16),
            fence_generation: 0,
            outcome: "cleared",
            blocking_count: 0,
            blocking_codes: [],
            inventory_checksum: checksum,
            clearance_digest: clearance,
            check_results: {},
            summary: {},
            reason: "Cross-tenant forge",
            created_at: Time.current
          )
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
    end

    expect { TimekeepingHandoffRehearsal.limit(1).load }
      .to raise_error(TenantScope::MissingContextError, /timekeeping_handoff_rehearsals/)
    expect { TimekeepingHandoffRehearsalItem.limit(1).load }
      .to raise_error(TenantScope::MissingContextError, /timekeeping_handoff_rehearsal_items/)
  end
end
