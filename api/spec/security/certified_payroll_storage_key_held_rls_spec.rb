# frozen_string_literal: true

require "rails_helper"

# docs/certified-payroll/BUILD_PLAN.md CP-1.8a: certified_payroll_storage_key_held
# is a narrow STABLE SECURITY DEFINER function (row_security off, pinned
# search_path) that only payroll_app may run. db/rls_runtime_role.sql grants
# it, because on a fresh bootstrap the role doesn't exist yet when the
# migration runs. Proven under the enforced, non-owner payroll_app role: it
# sees a held record of any company from inside one company's tenant scope,
# and still returns only a boolean.
RSpec.describe "certified_payroll_storage_key_held database function", :rls do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let(:signature) { CertifiedPayrollRetentionGuards::HELD_KEY_SIGNATURE }
  let(:company) { create(:company, demo: true) }
  let(:other) { create(:company, demo: true) }
  let(:actor) { create(:user, company: company) }
  let(:signer) { create(:user, company: company, organization: company.organization) }

  before { allow(RlsContextGuard).to receive(:mode).and_return("raise") }

  def held_key!
    key = "certified_payroll/company_#{company.id}/signed_reports/2026/06/#{SecureRandom.uuid}.pdf"
    TenantScope.with_company(company.id) do
      project = CertifiedPayrollProject.create!(company: company, code: "PROJ-A", name: "Project A", contractor_role: "prime", created_by: actor)
      period = create(:pay_period, :committed, company: company, start_date: Date.new(2026, 6, 7), end_date: Date.new(2026, 6, 13),
        pay_date: Date.new(2026, 6, 19))
      report = raw_certified_report!(company: company, project: project, actor: actor, week: period.start_date, pay_period: period)
      report.update!(status: "ready_for_signature", ready_at: Time.current, ready_by: actor)
      raw_signature!(report: report, official: designate_official!(company, signer, actor: actor), pdf_storage_key: key)
    end
    key
  end

  it "is granted to payroll_app by the runtime role script, and to no one else" do
    expect(File.read(Rails.root.join("db/rls_runtime_role.sql")))
      .to include("GRANT EXECUTE ON FUNCTION #{signature} TO payroll_app;")
    row = connection.select_one(<<~SQL)
      SELECT p.prosecdef, p.provolatile, p.proconfig::text AS config,
        has_function_privilege('public', p.oid, 'EXECUTE') AS public_execute
      FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
      WHERE n.nspname = current_schema() AND p.oid = #{connection.quote(signature)}::regprocedure
    SQL
    expect(row).to include("prosecdef" => true, "provolatile" => "s", "public_execute" => false)
    expect(row.fetch("config")).to include("row_security=off", "search_path=pg_catalog, pg_temp")
  end

  it "runs as the enforced payroll_app role from another company's scope, and answers only a boolean" do
    key = held_key!
    loose = "certified_payroll/company_#{company.id}/signed_reports/2026/12/#{SecureRandom.uuid}.pdf"
    enforce_as_runtime_role!
    expect(connection.select_value("SELECT has_function_privilege('payroll_app', #{connection.quote(signature)}, 'EXECUTE')")).to be(true)

    TenantScope.with_company(other.id) do
      expect(CertifiedPayrollSignature.where(pdf_storage_key: key)).to be_empty
      expect(CertifiedPayroll::RetentionHold.held?(key)).to be(true)
      expect(CertifiedPayroll::RetentionHold.held?(loose)).to be(false)
      expect(CertifiedPayroll::RetentionHold.held?("certified_payroll/company_#{company.id}/./signed_reports/x.pdf")).to be(true)
      result = connection.select_all("SELECT #{CertifiedPayrollRetentionGuards::HELD_KEY}(#{connection.quote(key)})")
      expect(result.columns.size).to eq(1)
      expect(result.rows).to eq([ [ true ] ])
    end
  end
end
