# frozen_string_literal: true

require "rails_helper"

RSpec.describe "payroll_run_receipts RLS isolation and immutability", :rls, type: :model do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:company_a) { create(:company, demo: true) }
  let!(:company_b) { create(:company, demo: true) }
  let!(:period_a) do
    TenantScope.as_system(reason: "Fixture") do
      create(:pay_period, :committed, company: company_a, committed_at: Time.current)
    end
  end
  let!(:period_b) do
    TenantScope.as_system(reason: "Fixture") do
      create(:pay_period, :committed, company: company_b, committed_at: Time.current)
    end
  end

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    enforce_as_runtime_role!
  end

  it "classifies payroll_run_receipts as direct-protected in RlsTables" do
    expect(RlsTables::RLS_PROTECTED_TABLES).to include("payroll_run_receipts")
    expect(RlsTables::RLS_PARENT_PROTECTED_TABLES).not_to have_key("payroll_run_receipts")
  end

  it "isolates rows by company_id under payroll_app, allows authorized system reads, and blocks SQL UPDATE/DELETE" do
    receipt_a = TenantScope.with_company(company_a.id) do
      PayrollRunReceipts::Generator.create!(pay_period: period_a, run_kind: "regular")
    end
    receipt_b = TenantScope.with_company(company_b.id) do
      PayrollRunReceipts::Generator.create!(pay_period: period_b, run_kind: "regular")
    end

    expect(connection.select_value("SELECT current_user")).to eq("payroll_app")

    TenantScope.with_company(company_a.id) do
      expect(PayrollRunReceipt.pluck(:id)).to eq([ receipt_a.id ])
      expect(PayrollRunReceipt.where(id: receipt_b.id).count).to eq(0)

      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute(
            "UPDATE payroll_run_receipts SET receipt_number = 'RCP-2099-9999' WHERE id = #{receipt_a.id}"
          )
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /payroll_run_receipts are append-only/)

      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute("DELETE FROM payroll_run_receipts WHERE id = #{receipt_a.id}")
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /payroll_run_receipts are append-only/)
    end

    TenantScope.with_company(company_b.id) do
      expect(PayrollRunReceipt.pluck(:id)).to eq([ receipt_b.id ])
      expect(PayrollRunReceipt.where(id: receipt_a.id).count).to eq(0)
    end

    TenantScope.as_system(reason: "Verify authorized system-scope read across tenants") do
      expect(PayrollRunReceipt.where(id: [ receipt_a.id, receipt_b.id ]).pluck(:id))
        .to contain_exactly(receipt_a.id, receipt_b.id)
    end
  end
end
