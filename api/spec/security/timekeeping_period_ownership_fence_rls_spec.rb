# frozen_string_literal: true

require "rails_helper"

# p3.16 (#889): fences and their events belong to one company. A company never
# sees, changes or forges another company's handoff, and the runtime role
# cannot rewrite the append-only history.
RSpec.describe "Timekeeping period ownership fence RLS isolation", :rls, type: :model do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let(:tables) { %w[timekeeping_period_ownership_fences timekeeping_period_ownership_fence_events] }
  let!(:company_a) { create(:company, demo: true, payroll_environment: "live", name: "Fence RLS A") }
  let!(:company_b) { create(:company, demo: true, payroll_environment: "live", name: "Fence RLS B") }
  let!(:admin_a) { create(:user, role: :org_admin, organization: company_a.organization, company: company_a) }

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    enforce_as_runtime_role!
  end

  it "registers both tables as direct-protected" do
    tables.each do |table|
      expect(RlsTables::RLS_PROTECTED_TABLES).to include(table)
      expect(RlsTables::RLS_PARENT_PROTECTED_TABLES).not_to have_key(table)
    end
  end

  it "isolates fences and events by company and keeps the history append-only for the runtime role" do
    ids = TenantScope.with_company(company_a.id) do
      fence = TimekeepingPeriodOwnershipFence.create!(company_id: company_a.id, native_effective_on: Date.new(2026, 12, 16),
        updated_by_user: admin_a, state: "activating_native", activation_generation: 1)
      event = TimekeepingPeriodOwnershipFenceEvent.create!(
        company_id: company_a.id, fence: fence, actor_user: admin_a, event_type: "activation_begun", outcome: "applied",
        from_state: "legacy_only", to_state: "activating_native", activation_generation: 1,
        native_effective_on: fence.native_effective_on, request_id: SecureRandom.uuid, reason: "Cut over"
      )
      expect do
        ActiveRecord::Base.transaction(requires_new: true) { TimekeepingPeriodOwnershipFenceEvent.where(id: event.id).delete_all }
      end.to raise_error(ActiveRecord::StatementInvalid, /append-only/)
      expect(Timekeeping::PeriodOwnershipFence.ownership_for(company: company_a, work_date: Date.new(2026, 12, 16))).to eq(:native)
      { fence: fence.id, event: event.id }
    end

    TenantScope.with_company(company_b.id) do
      expect(TimekeepingPeriodOwnershipFence.where(id: ids[:fence])).to be_empty
      expect(TimekeepingPeriodOwnershipFenceEvent.where(id: ids[:event])).to be_empty
      expect(TimekeepingPeriodOwnershipFence.where(id: ids[:fence]).update_all(state: "legacy_only")).to eq(0)
      # Another company's fence is invisible, so it cannot fence or unfence this one.
      expect(Timekeeping::PeriodOwnershipFence.ownership_for(company: company_b, work_date: Date.new(2026, 12, 16))).to eq(:unconfigured)
      expect(Timekeeping::PeriodOwnershipFence.fence_for(company_a)).to be_nil
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          TimekeepingPeriodOwnershipFence.create!(company_id: company_a.id, native_effective_on: Date.new(2026, 12, 16),
            updated_by_user: admin_a)
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
    end

    expect { TimekeepingPeriodOwnershipFence.limit(1).load }.to raise_error(TenantScope::MissingContextError, /timekeeping_period_ownership_fences/)
    expect { TimekeepingPeriodOwnershipFenceEvent.limit(1).load }.to raise_error(TenantScope::MissingContextError, /timekeeping_period_ownership_fence_events/)
  end
end
