# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Workforce evidence holds RLS isolation (p5.01)", :rls, type: :model do
  include EnforcedRlsHelpers
  include WorkforceEvidenceHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:company_a) { aire_demo_company(name: "Holds RLS A") }
  let!(:company_b) { aire_demo_company(name: "Holds RLS B") }
  let!(:admin_a) { create(:user, role: :org_admin, organization: company_a.organization, company: company_a) }
  let!(:admin_b) { create(:user, role: :org_admin, organization: company_b.organization, company: company_b) }
  let!(:employee_b) { TenantScope.as_system(reason: "Fixture") { create(:employee, company: company_b, first_name: "Bo", last_name: "Other") } }

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    enforce_as_runtime_role!
  end

  it "registers the holds table as direct-protected (EXPECT_RLS EXPECTED_PAYROLL_RLS_TABLES)" do
    expect(RlsTables::RLS_PROTECTED_TABLES).to include("external_workforce_evidence_holds")
    expect(RlsTables::RLS_PARENT_PROTECTED_TABLES).not_to have_key("external_workforce_evidence_holds")
    expect(RlsTables::RLS_PROTECTED_TABLES.size + RlsTables::RLS_PARENT_PROTECTED_TABLES.size).to eq(EXPECTED_PAYROLL_RLS_TABLES)
  end

  it "isolates holds by company, refuses a cross-company scope, and keeps holds release-only for the runtime role" do
    retention = Timekeeping::Retirement::WorkforceEvidenceRetention.new(company: company_a)
    hold = retention.place_hold!(authorize: ->(_locked) { admin_a }, scope_kind: "company", reason: "Company A litigation hold")

    TenantScope.with_company(company_a.id) do
      expect(ExternalWorkforceEvidenceHold.where(id: hold[:id]).count).to eq(1)
      expect { ActiveRecord::Base.transaction(requires_new: true) { ExternalWorkforceEvidenceHold.where(id: hold[:id]).delete_all } }
        .to raise_error(ActiveRecord::StatementInvalid, /cannot be deleted/)
      # The tenant foreign key refuses another company's worker in this company's hold.
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          ExternalWorkforceEvidenceHold.create!(company_id: company_a.id, scope_kind: "employee", employee_id: employee_b.id,
            reason: "Cross-company worker hold", placed_by_user_id: admin_a.id, placed_at: Time.current)
        end
      end.to raise_error(ActiveRecord::InvalidForeignKey)
    end

    TenantScope.with_company(company_b.id) do
      expect(ExternalWorkforceEvidenceHold.where(id: hold[:id])).to be_empty
      expect(ExternalWorkforceEvidenceHold.where(id: hold[:id]).update_all(released_at: Time.current)).to eq(0)
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          ExternalWorkforceEvidenceHold.create!(company_id: company_a.id, scope_kind: "company", reason: "Cross-tenant insert attempt",
            placed_by_user_id: admin_b.id, placed_at: Time.current)
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
    end

    expect { ExternalWorkforceEvidenceHold.limit(1).load }.to raise_error(TenantScope::MissingContextError, /external_workforce_evidence_holds/)
  end
end
