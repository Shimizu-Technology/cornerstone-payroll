# frozen_string_literal: true

require "rails_helper"

# docs/certified-payroll/BUILD_PLAN.md CP-0.3: the three setup tables are
# company-protected, isolate tenants under the runtime role, and keep their
# archive-only and identity guards when RLS is enforced.
RSpec.describe "Certified payroll setup tables RLS isolation", :rls, type: :model do
  include EnforcedRlsHelpers

  let(:tables) { %w[certified_payroll_projects certified_payroll_project_regimes certified_payroll_classifications].freeze }
  let(:connection) { ActiveRecord::Base.connection }
  let!(:company_a) { create(:company, demo: true) }
  let!(:company_b) { create(:company, demo: true) }

  def fixture_for(company)
    TenantScope.as_system(reason: "Fixture") do
      actor = create(:user, company: company)
      project = CertifiedPayrollProject.create!(company: company, code: "P-#{company.id}", name: "Project", contractor_role: "prime", created_by: actor)
      {
        actor: actor, project: project,
        regime: CertifiedPayrollProjectRegime.create!(company: company, project: project, regime_key: "federal_dbra",
          effective_on: Date.new(2026, 1, 1), created_by: actor),
        classification: CertifiedPayrollClassification.create!(company: company, code: "C-#{company.id}", name: "Carpenter #{company.id}", created_by: actor)
      }
    end
  end

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    @a = fixture_for(company_a)
    @b = fixture_for(company_b)
    enforce_as_runtime_role!
  end

  it "registers each table as directly company-protected" do
    tables.each do |table|
      expect(RlsTables::RLS_PROTECTED_TABLES).to include(table)
      expect(RlsTables::RLS_PARENT_PROTECTED_TABLES).not_to have_key(table)
      expect(RlsTables::RLS_GLOBAL_TABLES).not_to include(table)
    end
  end

  it "shows each company only its own rows under payroll_app, and refuses a write into the other company" do
    expect(connection.select_value("SELECT current_user")).to eq("payroll_app")

    { CertifiedPayrollProject => :project, CertifiedPayrollProjectRegime => :regime, CertifiedPayrollClassification => :classification }
      .each do |model, kind|
        TenantScope.with_company(company_a.id) do
          expect(model.pluck(:id)).to eq([ @a.fetch(kind).id ])
          expect(model.where(id: @b.fetch(kind).id)).to be_empty
        end
        TenantScope.with_company(company_b.id) { expect(model.pluck(:id)).to eq([ @b.fetch(kind).id ]) }
      end

    TenantScope.with_company(company_a.id) do
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          CertifiedPayrollClassification.create!(company_id: company_b.id, code: "X", name: "X", created_by_user_id: @a.fetch(:actor).id)
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
    end

    TenantScope.as_system(reason: "Verify authorized system-scope read across tenants") do
      expect(CertifiedPayrollProject.where(id: [ @a.fetch(:project).id, @b.fetch(:project).id ]).count).to eq(2)
    end
  end

  it "keeps the archive-only and identity guards working under payroll_app" do
    TenantScope.with_company(company_a.id) do
      { "DELETE FROM certified_payroll_projects WHERE id = #{@a.fetch(:project).id}" => /certified_retention_locked/,
        "DELETE FROM certified_payroll_classifications WHERE id = #{@a.fetch(:classification).id}" => /archived, never deleted/,
        "UPDATE certified_payroll_project_regimes SET regime_key = 'govguam_ch55' WHERE id = #{@a.fetch(:regime).id}" => /keeps its project and regime/ }
        .each do |statement, message|
          expect { ActiveRecord::Base.transaction(requires_new: true) { connection.execute(statement) } }
            .to raise_error(ActiveRecord::StatementInvalid, message)
        end

      project = CertifiedPayrollProject.find(@a.fetch(:project).id)
      project.update!(status: "archived", archived_at: Time.current, archived_by: @a.fetch(:actor))
      expect(project.reload).to be_archived
      CertifiedPayrollProjectRegime.find(@a.fetch(:regime).id).destroy!
      expect(CertifiedPayrollProjectRegime.count).to eq(0)
    end
  end
end
