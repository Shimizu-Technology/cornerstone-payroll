# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Employee W-4 draft RLS", :rls do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }

  def draft_for(company)
    TenantScope.with_company(company.id) do
      employee = create(:employee, company: company)
      user = create(:user, role: :portal_employee, company: company, organization: company.organization)
      link = EmployeeAccountLink.create!(company: company, employee: employee, user: user, status: "active")
      EmployeeW4Draft.create!(company: company, employee: employee, user: user, employee_account_link: link,
        form_year: 2026, expires_at: 24.hours.from_now)
    end
  end

  it "scopes every operation by company and clears a draft when the link ends" do
    a = draft_for(create(:company))
    b = draft_for(create(:company))
    connection.execute("SET CONSTRAINTS ALL IMMEDIATE")
    enforce_as_runtime_role!

    TenantScope.with_company(a.company_id) do
      expect(EmployeeW4Draft.ids).to eq([ a.id ])
      expect(EmployeeW4Draft.where(id: b.id).update_all(form_year: 2027)).to eq(0)
      expect(EmployeeW4Draft.where(id: b.id).delete_all).to eq(0)
      attempt = b.attributes.except("id")
      expect do
        EmployeeW4Draft.transaction(requires_new: true) { EmployeeW4Draft.insert_all!([ attempt ], returning: false) }
      end.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
      a.employee_account_link.update!(status: "revoked")
      expect(EmployeeW4Draft.ids).to be_empty
    end
    TenantScope.with_company(b.company_id) { expect(EmployeeW4Draft.ids).to eq([ b.id ]) }
  end
end
