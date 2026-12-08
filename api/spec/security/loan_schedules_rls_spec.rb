# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Loan deduction schedule tables RLS isolation", :rls, type: :model do
  include EnforcedRlsHelpers

  TABLES = %w[employee_loan_schedule_entries pay_period_loan_schedule_decisions payroll_item_loan_schedule_lines].freeze

  let(:connection) { ActiveRecord::Base.connection }
  let!(:company_a) { create(:company, demo: true) }
  let!(:company_b) { create(:company, demo: true) }

  def fixture_for(company)
    TenantScope.as_system(reason: "Fixture") do
      actor = create(:user, company: company)
      employee = create(:employee, company: company)
      period = create(:pay_period, company: company)
      item = create(:payroll_item, company: company, employee: employee, pay_period: period)
      loan = scheduled_loan!(employee, actor: actor)
      activation = schedule_activation!(company, actor)
      {
        entry: due_entry!(loan, pay_period: period),
        decision: PayPeriodLoanScheduleDecision.create!(pay_period: period, decided_by: actor, decision: "scheduled_payday",
          reason: "Confirmed with the client"),
        line: schedule_line!(item: item, loan: loan, activation: activation)
      }
    end
  end

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    @a = fixture_for(company_a)
    @b = fixture_for(company_b)
    enforce_as_runtime_role!
  end

  it "registers each table as directly company-protected" do
    TABLES.each do |table|
      expect(RlsTables::RLS_PROTECTED_TABLES).to include(table)
      expect(RlsTables::RLS_PARENT_PROTECTED_TABLES).not_to have_key(table)
    end
  end

  it "shows each company only its own rows under payroll_app, and keeps the ledger append-only" do
    expect(connection.select_value("SELECT current_user")).to eq("payroll_app")

    { EmployeeLoanScheduleEntry => :entry, PayPeriodLoanScheduleDecision => :decision,
      PayrollItemLoanScheduleLine => :line }.each do |model, kind|
      TenantScope.with_company(company_a.id) do
        expect(model.pluck(:id)).to eq([ @a.fetch(kind).id ])
        expect(model.where(id: @b.fetch(kind).id)).to be_empty
      end
      TenantScope.with_company(company_b.id) do
        expect(model.pluck(:id)).to eq([ @b.fetch(kind).id ])
      end
    end

    TenantScope.with_company(company_a.id) do
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute("DELETE FROM employee_loan_schedule_entries WHERE id = #{@a.fetch(:entry).id}")
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /employee_loan_schedule_entries are append-only/)
    end

    TenantScope.as_system(reason: "Verify authorized system-scope read across tenants") do
      expect(EmployeeLoanScheduleEntry.where(id: [ @a.fetch(:entry).id, @b.fetch(:entry).id ]).count).to eq(2)
    end
  end
end
