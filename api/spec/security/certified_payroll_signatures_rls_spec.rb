# frozen_string_literal: true

require "rails_helper"

# docs/certified-payroll/BUILD_PLAN.md CP-1.7: certifying officials and
# Statement of Compliance signatures are company-protected and isolate
# tenants under the runtime role.
RSpec.describe "Certified payroll signatures RLS isolation", :rls, type: :model do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:company_a) { create(:company, demo: true) }
  let!(:company_b) { create(:company, demo: true) }

  def fixture_for(company)
    TenantScope.as_system(reason: "Fixture") do
      actor = create(:user, company: company)
      project = CertifiedPayrollProject.create!(company: company, code: "PROJ-A", name: "Project A", contractor_role: "prime", created_by: actor)
      report = raw_certified_report!(company: company, project: project, actor: actor)
      report.update!(status: "ready_for_signature", ready_at: Time.current, ready_by: actor)
      official = designate_official!(company, actor)
      { actor: actor, official: official, signature: raw_signature!(report: report, official: official) }
    end
  end

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    @a = fixture_for(company_a)
    @b = fixture_for(company_b)
    @spare = TenantScope.as_system(reason: "Fixture") { create(:user, company: company_b) }
    enforce_as_runtime_role!
  end

  it "registers both tables as directly company-protected" do
    %w[certified_payroll_certifying_officials certified_payroll_signatures].each do |table|
      expect(RlsTables::RLS_PROTECTED_TABLES).to include(table)
      expect(RlsTables::RLS_GLOBAL_TABLES).not_to include(table)
    end
  end

  it "shows each company only its own officials and signatures under payroll_app" do
    expect(connection.select_value("SELECT current_user")).to eq("payroll_app")

    TenantScope.with_company(company_a.id) do
      expect(CertifiedPayrollSignature.pluck(:id)).to eq([ @a.fetch(:signature).id ])
      expect(CertifiedPayrollCertifyingOfficial.pluck(:id)).to eq([ @a.fetch(:official).id ])
      expect do
        ActiveRecord::Base.transaction(requires_new: true) { designate_official!(company_b, @spare, actor: @b.fetch(:actor), title: "Owner") }
      end.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
    end
    TenantScope.with_company(company_b.id) { expect(CertifiedPayrollSignature.pluck(:id)).to eq([ @b.fetch(:signature).id ]) }
  end
end
