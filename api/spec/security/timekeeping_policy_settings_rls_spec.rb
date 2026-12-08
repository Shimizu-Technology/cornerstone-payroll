# frozen_string_literal: true

require "rails_helper"

# p1.08 B5: a company's timekeeping policy stays inside the company.
RSpec.describe "Timekeeping policy settings RLS isolation", :rls, type: :model do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }

  let!(:company_a) { create(:company, name: "Policy RLS A") }
  let!(:company_b) { create(:company, name: "Policy RLS B", organization: company_a.organization) }
  let!(:admin_a) { create(:user, role: :org_admin, organization: company_a.organization, company: company_a) }

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    enforce_as_runtime_role!
  end

  it "is registered as direct-protected" do
    expect(RlsTables::RLS_PROTECTED_TABLES).to include("timekeeping_policy_settings")
    expect(RlsTables::RLS_PARENT_PROTECTED_TABLES).not_to have_key("timekeeping_policy_settings")
  end

  it "isolates the row by company, reads defaults for the other company and refuses cross-company writes" do
    setting_id = TenantScope.with_company(company_a.id) do
      Timekeeping::PolicySettings.update!(company: company_a, actor: admin_a,
        attributes: { "long_meal_threshold_minutes" => 120 }, expected_version: 1)
      TimekeepingPolicySetting.sole.id
    end

    TenantScope.with_company(company_b.id) do
      expect(TimekeepingPolicySetting.where(id: setting_id)).to be_empty
      expect(Timekeeping::PolicySettings.for(company_a)).to have_attributes(persisted: false, long_meal_threshold_minutes: 90)
      expect(TimekeepingPolicySetting.where(id: setting_id).update_all(long_meal_threshold_minutes: 60, version: 3)).to eq(0)
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          TimekeepingPolicySetting.create!(company_id: company_a.id, stale_shift_hours: 20)
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
    end

    TenantScope.with_company(company_a.id) do
      expect(Timekeeping::PolicySettings.for(company_a)).to have_attributes(persisted: true, long_meal_threshold_minutes: 120,
        version: 2)
    end

    expect { TimekeepingPolicySetting.limit(1).load }.to raise_error(TenantScope::MissingContextError, /timekeeping_policy_settings/)
  end
end
