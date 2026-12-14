# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Pay run worksheet draft RLS", :rls do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }

  def draft_for(company)
    TenantScope.with_company(company.id) do
      period = create(:pay_period, company: company)
      employee = create(:employee, company: company)
      PayPeriodWorksheetDraft.create!(pay_period: period, company: company, lock_version: 1,
        payload: { "employees" => { employee.id.to_s => { "bonus" => 10 } }, "additional_employee_ids" => [] })
    end
  end

  it "scopes every operation by company and refuses a draft pointing at another company's run" do
    a = draft_for(create(:company))
    b = draft_for(create(:company))
    b_unoccupied = TenantScope.with_company(b.company_id) { create(:pay_period, company: b.company) }
    connection.execute("SET CONSTRAINTS ALL IMMEDIATE")
    enforce_as_runtime_role!

    TenantScope.with_company(a.company_id) do
      expect(PayPeriodWorksheetDraft.ids).to eq([ a.id ])
      expect(PayPeriodWorksheetDraft.where(id: b.id).update_all(lock_version: 9)).to eq(0)
      expect(PayPeriodWorksheetDraft.where(id: b.id).delete_all).to eq(0)
      attempt = b.attributes.except("id")
      expect do
        PayPeriodWorksheetDraft.transaction(requires_new: true) { PayPeriodWorksheetDraft.insert_all!([ attempt ], returning: false) }
      end.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
      # Own company id, another company's unoccupied run: the tenant foreign key
      # refuses it (not the unique pay_period_id index).
      cross = a.attributes.except("id").merge("pay_period_id" => b_unoccupied.id)
      expect do
        PayPeriodWorksheetDraft.transaction(requires_new: true) { PayPeriodWorksheetDraft.insert_all!([ cross ], returning: false) }
      end.to raise_error(ActiveRecord::InvalidForeignKey, /fk_pay_period_worksheet_drafts_pay_period_tenant/)
    end
    TenantScope.with_company(b.company_id) do
      expect(PayPeriodWorksheetDraft.ids).to eq([ b.id ])
      expect(PayPeriodWorksheetDraft.find(b.id).lock_version).to eq(1)
    end
  end
end
