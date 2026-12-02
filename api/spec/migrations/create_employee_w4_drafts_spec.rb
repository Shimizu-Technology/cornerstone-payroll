# frozen_string_literal: true

require "rails_helper"

RSpec.describe "W-4 draft protection" do
  let(:connection) { ActiveRecord::Base.connection }

  it "installs validated link and user constraints, and refuses a mismatched worker or an SSN key" do
    constraints = connection.select_values(<<~SQL)
      SELECT conname FROM pg_constraint
      WHERE conrelid = 'employee_w4_drafts'::regclass AND convalidated
    SQL
    expect(constraints).to include("fk_w4_drafts_employee_link", "fk_w4_drafts_user", "w4_draft_masked_entries_check")

    company = create(:company)
    employee = create(:employee, company: company)
    user = create(:user, company: company, organization: company.organization, role: :portal_employee)
    link = EmployeeAccountLink.create!(company: company, employee: employee, user: user, status: "active")
    attributes = { company_id: company.id, employee_id: employee.id, employee_account_link_id: link.id,
                   user_id: user.id, form_year: 2026, expires_at: 1.day.from_now }
    wrong_employee = create(:employee, company: company)
    expect do
      EmployeeW4Draft.transaction(requires_new: true) { EmployeeW4Draft.insert_all!([ attributes.merge(employee_id: wrong_employee.id) ]) }
    end.to raise_error(ActiveRecord::InvalidForeignKey, /fk_w4_drafts_employee_link/)
    expect do
      EmployeeW4Draft.transaction(requires_new: true) { EmployeeW4Draft.insert_all!([ attributes.merge(entries: { ssn: "synthetic" }) ]) }
    end.to raise_error(ActiveRecord::StatementInvalid, /w4_draft_masked_entries_check/)
  end
end
