# frozen_string_literal: true

require "rails_helper"

RSpec.describe "accounting_handoff_measurements RLS isolation", :rls, type: :model do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:organization) { create(:organization) }
  let!(:company_a) { create(:company, organization: organization) }
  let!(:company_b) { create(:company, organization: organization) }
  let!(:staff) { create(:user, role: :org_admin, organization: organization, company: company_a) }
  let!(:period_a) { TenantScope.as_system(reason: "Fixture") { create(:pay_period, :committed, company: company_a) } }
  let!(:period_b) { TenantScope.as_system(reason: "Fixture") { create(:pay_period, :committed, company: company_b) } }

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    enforce_as_runtime_role!
  end

  def log_session(company, period)
    TenantScope.with_company(company.id) do
      AccountingHandoffMeasurement.create!(company: company, pay_period: period, minutes_spent: 40,
        recorded_by: staff, recorded_at: Time.current)
    end
  end

  it "classifies accounting_handoff_measurements as direct-protected in RlsTables" do
    expect(RlsTables::RLS_PROTECTED_TABLES).to include("accounting_handoff_measurements")
    expect(RlsTables::RLS_PARENT_PROTECTED_TABLES).not_to have_key("accounting_handoff_measurements")
    expect(RlsTables::RLS_PROTECTED_TABLES.size).to eq(220)
  end

  it "isolates rows by company under payroll_app and refuses a cross-company insert" do
    own = log_session(company_a, period_a)
    foreign = log_session(company_b, period_b)

    expect(connection.select_value("SELECT current_user")).to eq("payroll_app")

    TenantScope.with_company(company_a.id) do
      expect(AccountingHandoffMeasurement.pluck(:id)).to eq([ own.id ])
      expect(AccountingHandoffMeasurement.where(id: foreign.id).update_all(minutes_spent: 1)).to eq(0)
      expect(AccountingHandoffMeasurement.where(id: foreign.id).delete_all).to eq(0)
      expect do
        AccountingHandoffMeasurement.transaction(requires_new: true) do
          AccountingHandoffMeasurement.insert_all!([ { company_id: company_b.id, minutes_spent: 10, error_count: 0,
            target_system: "quickbooks", recorded_by_id: staff.id, recorded_at: Time.current,
            created_at: Time.current, updated_at: Time.current } ])
        end
      end.to raise_error(ActiveRecord::StatementInvalid) { |error| expect(error.cause).to be_a(PG::InsufficientPrivilege) }
    end

    TenantScope.as_system(reason: "Verify authorized system-scope read across tenants") do
      expect(AccountingHandoffMeasurement.where(id: [ own.id, foreign.id ]).pluck(:minutes_spent)).to eq([ 40, 40 ])
    end
  end
end
