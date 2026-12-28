# frozen_string_literal: true

require "rails_helper"

# docs/certified-payroll/BUILD_PLAN.md CP-2.2: portal mappings are
# company-protected and isolate tenants under the runtime role.
RSpec.describe "Certified payroll portal mappings RLS isolation", :rls, type: :model do
  include EnforcedRlsHelpers

  let(:table) { "certified_payroll_portal_mappings" }
  let(:connection) { ActiveRecord::Base.connection }
  let!(:company_a) { create(:company, demo: true) }
  let!(:company_b) { create(:company, demo: true) }

  def fixture_for(company)
    TenantScope.as_system(reason: "Fixture") do
      actor = create(:user, company: company)
      project = CertifiedPayrollProject.create!(company: company, code: "PROJ-A", name: "Project A", contractor_role: "prime", created_by: actor)
      mapping = CertifiedPayrollPortalMapping.create!(company: company, project: project, portal_type: "custom_csv",
        created_by: actor, updated_by: actor)
      { actor: actor, project: project, mapping: mapping }
    end
  end

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    @a = fixture_for(company_a)
    @b = fixture_for(company_b)
    enforce_as_runtime_role!
  end

  it "registers the table as directly company-protected" do
    expect(RlsTables::RLS_PROTECTED_TABLES).to include(table)
    expect(RlsTables::RLS_PARENT_PROTECTED_TABLES).not_to have_key(table)
    expect(RlsTables::RLS_GLOBAL_TABLES).not_to include(table)
  end

  it "shows each company only its own mappings under payroll_app, and refuses a write into the other company" do
    expect(connection.select_value("SELECT current_user")).to eq("payroll_app")

    TenantScope.with_company(company_a.id) do
      expect(CertifiedPayrollPortalMapping.pluck(:id)).to eq([ @a.fetch(:mapping).id ])
      expect(connection.select_value("UPDATE #{table} SET include_pii = false WHERE id = #{@b.fetch(:mapping).id} RETURNING id")).to be_nil
      expect(connection.select_value("DELETE FROM #{table} WHERE id = #{@b.fetch(:mapping).id} RETURNING id")).to be_nil
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          CertifiedPayrollPortalMapping.create!(company: company_b, project: @b.fetch(:project), portal_type: "emars",
            created_by: @b.fetch(:actor), updated_by: @b.fetch(:actor))
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
    end
    TenantScope.with_company(company_b.id) { expect(CertifiedPayrollPortalMapping.pluck(:id)).to eq([ @b.fetch(:mapping).id ]) }
  end

  it "refuses a mapping that points at another company's project (composite tenant key)" do
    TenantScope.as_system(reason: "Spec") do
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute(<<~SQL)
            INSERT INTO #{table} (company_id, project_id, portal_type, created_by_user_id, updated_by_user_id, created_at, updated_at)
            VALUES (#{company_a.id}, #{@b.fetch(:project).id}, 'emars', #{@a.fetch(:actor).id}, #{@a.fetch(:actor).id}, now(), now())
          SQL
        end
      end.to raise_error(ActiveRecord::InvalidForeignKey)
    end
  end
end
