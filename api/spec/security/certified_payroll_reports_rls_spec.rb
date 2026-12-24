# frozen_string_literal: true

require "rails_helper"

# docs/certified-payroll/BUILD_PLAN.md CP-1.5: weekly certified payroll
# reports are company-protected and isolate tenants under the runtime role.
RSpec.describe "Certified payroll reports RLS isolation", :rls, type: :model do
  include EnforcedRlsHelpers

  let(:table) { "certified_payroll_reports" }
  let(:connection) { ActiveRecord::Base.connection }
  let!(:company_a) { create(:company, demo: true) }
  let!(:company_b) { create(:company, demo: true) }

  def fixture_for(company)
    TenantScope.as_system(reason: "Fixture") do
      actor = create(:user, company: company)
      project = CertifiedPayrollProject.create!(company: company, code: "PROJ-A", name: "Project A", contractor_role: "prime", created_by: actor)
      { actor: actor, project: project, report: raw_certified_report!(company: company, project: project, actor: actor) }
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

  it "shows each company only its own reports under payroll_app, and refuses a write into the other company" do
    expect(connection.select_value("SELECT current_user")).to eq("payroll_app")

    TenantScope.with_company(company_a.id) do
      expect(CertifiedPayrollReport.pluck(:id)).to eq([ @a.fetch(:report).id ])
      expect(connection.select_value("UPDATE #{table} SET final_report = true WHERE id = #{@b.fetch(:report).id} RETURNING id")).to be_nil
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          raw_certified_report!(company: company_b, project: @b.fetch(:project), actor: @b.fetch(:actor), week: Date.new(2026, 6, 14), number: 2)
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
    end
    TenantScope.with_company(company_b.id) { expect(CertifiedPayrollReport.pluck(:id)).to eq([ @b.fetch(:report).id ]) }
  end
end
