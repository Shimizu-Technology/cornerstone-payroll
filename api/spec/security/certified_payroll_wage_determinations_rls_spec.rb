# frozen_string_literal: true

require "rails_helper"

# docs/certified-payroll/BUILD_PLAN.md CP-0.4: the wage determination and rate
# tables are company-protected, isolate tenants under the runtime role, and keep
# their guards (kept-never-deleted revisions, the layer date guard) when RLS is
# enforced.
RSpec.describe "Certified payroll wage determination tables RLS isolation", :rls, type: :model do
  include EnforcedRlsHelpers

  let(:tables) { %w[certified_payroll_wage_determinations certified_payroll_wd_rates].freeze }
  let(:connection) { ActiveRecord::Base.connection }
  let!(:company_a) { create(:company, demo: true) }
  let!(:company_b) { create(:company, demo: true) }

  def fixture_for(company)
    TenantScope.as_system(reason: "Fixture") do
      actor = create(:user, company: company)
      project = CertifiedPayrollProject.create!(company: company, code: "P-#{company.id}", name: "Project", contractor_role: "prime", created_by: actor)
      layer = CertifiedPayrollProjectRegime.create!(company: company, project: project, regime_key: "federal_dbra",
        effective_on: Date.new(2026, 1, 1), created_by: actor)
      classification = CertifiedPayrollClassification.create!(company: company, code: "C-#{company.id}", name: "Carpenter #{company.id}", created_by: actor)
      wd = CertifiedPayrollWageDetermination.create!(company: company, project: project, project_regime: layer, wd_number: "GU-#{company.id}",
        modification_number: "0", wd_source_type: "sam_dba", effective_on: Date.new(2026, 1, 2), ends_on: Date.new(2026, 6, 30), created_by: actor)
      rate = CertifiedPayrollWdRate.create!(company: company, wage_determination: wd, classification: classification,
        basic_hourly_rate: "17.48", fringe_hourly_rate: "1.25", created_by: actor)
      { actor: actor, project: project, layer: layer, classification: classification, wd: wd, rate: rate }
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

    { CertifiedPayrollWageDetermination => :wd, CertifiedPayrollWdRate => :rate }.each do |model, kind|
      TenantScope.with_company(company_a.id) do
        expect(model.pluck(:id)).to eq([ @a.fetch(kind).id ])
        expect(model.where(id: @b.fetch(kind).id)).to be_empty
      end
      TenantScope.with_company(company_b.id) { expect(model.pluck(:id)).to eq([ @b.fetch(kind).id ]) }
    end

    TenantScope.with_company(company_a.id) do
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          CertifiedPayrollWdRate.new(company_id: company_b.id, wage_determination_id: @b.fetch(:wd).id, classification_id: @b.fetch(:classification).id,
            basic_hourly_rate: "1", created_by_user_id: @a.fetch(:actor).id).save!(validate: false)
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          CertifiedPayrollWageDetermination.new(company_id: company_b.id, project_id: @b.fetch(:project).id, project_regime_id: @b.fetch(:layer).id,
            wd_number: "X", modification_number: "9", wd_source_type: "sam_dba", effective_on: Date.new(2026, 7, 1),
            created_by_user_id: @a.fetch(:actor).id).save!(validate: false)
        end
        # The guard trigger runs before the row-level check, and it can't see the other company's layer.
      end.to raise_error(ActiveRecord::StatementInvalid, /row-level security|belongs to a regime layer of its own project/)
    end

    TenantScope.as_system(reason: "Verify authorized system-scope read across tenants") do
      expect(CertifiedPayrollWageDetermination.where(id: [ @a.fetch(:wd).id, @b.fetch(:wd).id ]).count).to eq(2)
    end
  end

  it "cannot point a determination at another company's layer, even when the layer is hidden from the writer" do
    TenantScope.with_company(company_a.id) do
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          CertifiedPayrollWageDetermination.new(company_id: company_a.id, project_id: @b.fetch(:project).id, project_regime_id: @b.fetch(:layer).id,
            wd_number: "X", modification_number: "9", wd_source_type: "sam_dba", effective_on: Date.new(2026, 7, 1),
            created_by_user_id: @a.fetch(:actor).id).save!(validate: false)
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /belongs to a regime layer of its own project|foreign key/)
    end
  end

  it "keeps the guards working under payroll_app: kept revisions, identity, and the layer's dates" do
    TenantScope.with_company(company_a.id) do
      { "DELETE FROM certified_payroll_wage_determinations WHERE id = #{@a.fetch(:wd).id}" => /certified_retention_locked/,
        "UPDATE certified_payroll_wage_determinations SET project_regime_id = #{@a.fetch(:layer).id + 1000} WHERE id = #{@a.fetch(:wd).id}" =>
          /keeps its project, regime layer and creator/,
        "UPDATE certified_payroll_wd_rates SET classification_id = #{@a.fetch(:classification).id + 1000} WHERE id = #{@a.fetch(:rate).id}" =>
          /keeps its determination and classification/,
        "UPDATE certified_payroll_project_regimes SET effective_on = '2026-02-01' WHERE id = #{@a.fetch(:layer).id}" => /must keep covering its wage determinations/,
        "DELETE FROM certified_payroll_project_regimes WHERE id = #{@a.fetch(:layer).id}" => /fk_certified_payroll_wds_regime/ }
        .each do |statement, message|
          expect { ActiveRecord::Base.transaction(requires_new: true) { connection.execute(statement) } }
            .to raise_error(ActiveRecord::StatementInvalid, message)
        end

      # The guard's own reads of the layer and the determinations work under the runtime role.
      added = CertifiedPayrollWageDetermination.create!(company_id: company_a.id, project_id: @a.fetch(:project).id, project_regime_id: @a.fetch(:layer).id,
        wd_number: "GU-#{company_a.id}", modification_number: "1", wd_source_type: "sam_dba", effective_on: Date.new(2026, 7, 1), created_by_user_id: @a.fetch(:actor).id)
      expect(added).to be_persisted
      expect { ActiveRecord::Base.transaction(requires_new: true) { added.update_columns(effective_on: Date.new(2025, 1, 1)) } }
        .to raise_error(ActiveRecord::StatementInvalid, /must fall inside its regime layer/)

      CertifiedPayrollWdRate.find(@a.fetch(:rate).id).destroy!
      expect(CertifiedPayrollWdRate.count).to eq(0)
      CertifiedPayrollProjectRegime.find(@a.fetch(:layer).id).update!(effective_on: Date.new(2025, 12, 1), ends_on: Date.new(2026, 12, 31))
    end
  end
end
