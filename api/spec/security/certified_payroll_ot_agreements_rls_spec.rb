# frozen_string_literal: true

require "rails_helper"

# docs/certified-payroll/BUILD_PLAN.md CP-1.3b: advance overtime agreements are
# company-protected and isolate tenants under the runtime role.
RSpec.describe "Certified payroll overtime agreements RLS isolation", :rls, type: :model do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:company_a) { create(:company, demo: true) }
  let!(:company_b) { create(:company, demo: true) }

  def fixture_for(company)
    TenantScope.as_system(reason: "Fixture") do
      actor = create(:user, company: company)
      employee = create(:employee, company: company)
      agreement = CertifiedPayrollOtAgreement.create!(company: company, employee: employee, agreed_on: Date.new(2026, 1, 1),
        effective_on: Date.new(2026, 1, 4), document_storage_key: "certified_payroll/synthetic/#{company.id}.pdf", recorded_by: actor)
      { actor: actor, employee: employee, agreement: agreement }
    end
  end

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    @a = fixture_for(company_a)
    @b = fixture_for(company_b)
    enforce_as_runtime_role!
  end

  it "registers the table as directly company-protected" do
    expect(RlsTables::RLS_PROTECTED_TABLES).to include("certified_payroll_ot_agreements")
    expect(RlsTables::RLS_PARENT_PROTECTED_TABLES).not_to have_key("certified_payroll_ot_agreements")
    expect(RlsTables::RLS_GLOBAL_TABLES).not_to include("certified_payroll_ot_agreements")
  end

  it "shows each company only its own agreements under payroll_app, and refuses a write into the other company" do
    expect(connection.select_value("SELECT current_user")).to eq("payroll_app")
    TenantScope.with_company(company_a.id) do
      expect(CertifiedPayrollOtAgreement.pluck(:id)).to eq([ @a.fetch(:agreement).id ])
      expect(CertifiedPayrollOtAgreement.where(id: @b.fetch(:agreement).id)).to be_empty
    end
    TenantScope.with_company(company_b.id) { expect(CertifiedPayrollOtAgreement.pluck(:id)).to eq([ @b.fetch(:agreement).id ]) }

    TenantScope.with_company(company_a.id) do
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          CertifiedPayrollOtAgreement.insert!({ company_id: company_b.id, employee_id: @b.fetch(:employee).id, agreed_on: Date.new(2026, 1, 1),
            effective_on: Date.new(2026, 1, 4), document_storage_key: "x", recorded_by_user_id: @a.fetch(:actor).id,
            created_at: Time.current, updated_at: Time.current })
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
    end
  end
end
