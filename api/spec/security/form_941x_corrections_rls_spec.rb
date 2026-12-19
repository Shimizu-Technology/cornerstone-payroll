# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Form 941-X corrections RLS isolation", :rls, type: :model do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:organization) { create(:organization, status: "active") }
  let!(:company_a) { create(:company, organization: organization, name: "Form 941-X RLS Co A") }
  let!(:company_b) { create(:company, organization: organization, name: "Form 941-X RLS Co B") }
  let!(:admin) { create(:user, role: :org_admin, organization: organization, company: company_a) }

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    enforce_as_runtime_role!
  end

  def create_correction(company)
    TenantScope.with_company(company.id) do
      ModuleSwitch.turn_on!(company, Form941xCorrection::SWITCH_KEY, actor: admin, expected_id: nil)
      Form941x::CorrectionService.new(actor: admin).create!(
        company: company,
        attributes: {
          tax_year: 2025,
          quarter: 4,
          process_type: "underreported",
          line_values: { "line_8_ss_wages" => { "corrected" => "1100", "previously_reported" => "1000" } }
        }
      )
    end
  end

  it "registers form_941x_corrections as a direct company-protected table" do
    expect(RlsTables::RLS_PROTECTED_TABLES).to include("form_941x_corrections")
    expect(RlsTables::RLS_PARENT_PROTECTED_TABLES).not_to have_key("form_941x_corrections")
    expect(connection.select_value("SELECT current_user")).to eq("payroll_app")
    expect(connection.select_value("SELECT rolbypassrls FROM pg_roles WHERE rolname = current_user")).to be(false)
  end

  it "isolates corrections across tenants under payroll_app and allows authorized system reads" do
    correction_a = create_correction(company_a)
    correction_b = create_correction(company_b)

    TenantScope.with_company(company_a.id) do
      expect(Form941xCorrection.where(id: [ correction_a.id, correction_b.id ]).pluck(:id)).to eq([ correction_a.id ])
      expect(Form941xCorrection.where(id: correction_b.id).update_all(part4_explanation: "cross-tenant")).to eq(0)

      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute(ActiveRecord::Base.sanitize_sql_array([
            <<~SQL.squish,
              INSERT INTO form_941x_corrections
                (company_id, tax_year, quarter, sequence_number, process_type, amendment_track, created_at, updated_at)
              VALUES (?, 2025, 3, 1, 'underreported', 'adjustment', NOW(), NOW())
            SQL
            company_b.id
          ]))
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
    end

    TenantScope.with_company(company_b.id) do
      expect(Form941xCorrection.where(id: [ correction_a.id, correction_b.id ]).pluck(:id)).to eq([ correction_b.id ])
    end

    expect { Form941xCorrection.limit(1).load }.to raise_error(TenantScope::MissingContextError, /form_941x_corrections/)

    TenantScope.as_system(reason: "Authorized Form 941-X workspace navigation read") do
      expect(connection.select_value("SELECT current_setting('app.rls_mode', true)")).to eq("system")
      expect(Form941xCorrection.where(id: [ correction_a.id, correction_b.id ]).pluck(:id))
        .to contain_exactly(correction_a.id, correction_b.id)
    end
  end
end
