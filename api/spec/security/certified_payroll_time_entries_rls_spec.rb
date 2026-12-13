# frozen_string_literal: true

require "rails_helper"

# docs/certified-payroll/BUILD_PLAN.md CP-1.1: the certified hours table is
# company-protected, isolates tenants under the runtime role, and keeps its
# lock guard (it reads the pay period's current status) when RLS is enforced.
RSpec.describe "Certified payroll time entries RLS isolation", :rls, type: :model do
  include EnforcedRlsHelpers

  let(:table) { "certified_payroll_time_entries" }
  let(:connection) { ActiveRecord::Base.connection }
  let!(:company_a) { create(:company, demo: true) }
  let!(:company_b) { create(:company, demo: true) }

  def fixture_for(company)
    TenantScope.as_system(reason: "Fixture") do
      actor = create(:user, company: company)
      employee = create(:employee, company: company)
      period = create(:pay_period, company: company, start_date: Date.new(2026, 6, 7), end_date: Date.new(2026, 6, 13), pay_date: Date.new(2026, 6, 19))
      entry = CertifiedPayrollTimeEntry.create!(company: company, pay_period: period, employee: employee, work_date: Date.new(2026, 6, 8),
        workweek_started_on: Date.new(2026, 6, 7), sequence_in_day: 1, hours_worked: 8, source_type: "manual_entry", entered_by: actor)
      { actor: actor, employee: employee, period: period, entry: entry }
    end
  end

  def entry_values(owner, fixture, **overrides)
    { company_id: owner.id, pay_period_id: fixture.fetch(:period).id, employee_id: fixture.fetch(:employee).id, work_date: Date.new(2026, 6, 9),
      workweek_started_on: Date.new(2026, 6, 7), sequence_in_day: 1, hours_worked: 4, source_type: "manual_entry",
      entered_by_user_id: fixture.fetch(:actor).id }.merge(overrides)
  end

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    @a = fixture_for(company_a)
    @b = fixture_for(company_b)
    enforce_as_runtime_role!
  end

  it "registers the table as directly company-protected" do
    expect(RlsTables::RLS_PROTECTED_TABLES).to include(table)
    expect(RlsTables::RLS_PARENT_PROTECTED_TABLES).not_to have_key(table)
    expect(RlsTables::RLS_GLOBAL_TABLES).not_to include(table)
  end

  it "shows each company only its own entries under payroll_app, and refuses a write into the other company" do
    expect(connection.select_value("SELECT current_user")).to eq("payroll_app")

    TenantScope.with_company(company_a.id) do
      expect(CertifiedPayrollTimeEntry.pluck(:id)).to eq([ @a.fetch(:entry).id ])
      expect(CertifiedPayrollTimeEntry.where(id: @b.fetch(:entry).id)).to be_empty
      expect(connection.select_value("UPDATE #{table} SET hours_worked = 1 WHERE id = #{@b.fetch(:entry).id} RETURNING id")).to be_nil
      expect(connection.select_value("DELETE FROM #{table} WHERE id = #{@b.fetch(:entry).id} RETURNING id")).to be_nil

      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          CertifiedPayrollTimeEntry.new(entry_values(company_b, @b)).save!(validate: false)
        end
        # The guard runs before the row-level check, and it can't see the other company's pay period.
      end.to raise_error(ActiveRecord::StatementInvalid, /row-level security|pay period of its own company/)
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          # This company's id on the other company's pay period and employee.
          CertifiedPayrollTimeEntry.new(entry_values(company_a, @b)).save!(validate: false)
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /pay period of its own company|foreign key/)
    end
    TenantScope.with_company(company_b.id) { expect(CertifiedPayrollTimeEntry.pluck(:id)).to eq([ @b.fetch(:entry).id ]) }

    TenantScope.as_system(reason: "Verify authorized system-scope read across tenants") do
      expect(CertifiedPayrollTimeEntry.where(id: [ @a.fetch(:entry).id, @b.fetch(:entry).id ]).pluck(:hours_worked)).to eq([ 8, 8 ])
    end
  end

  it "keeps the lock guard working under payroll_app: open periods take changes, approved ones refuse them" do
    TenantScope.with_company(company_a.id) do
      added = CertifiedPayrollTimeEntry.create!(entry_values(company_a, @a))
      expect(added).to be_persisted

      PayPeriod.find(@a.fetch(:period).id).update_columns(status: "approved")
      { "UPDATE #{table} SET hours_worked = 2 WHERE id = #{added.id}" => /certified hours are locked/,
        "DELETE FROM #{table} WHERE id = #{added.id}" => /certified hours are locked/,
        "UPDATE #{table} SET employee_id = #{@a.fetch(:employee).id + 1000} WHERE id = #{added.id}" => /keeps its pay period and employee/,
        "TRUNCATE #{table}" => /cannot be truncated|permission denied/ }.each do |statement, message|
        expect { ActiveRecord::Base.transaction(requires_new: true) { connection.execute(statement) } }
          .to raise_error(ActiveRecord::StatementInvalid, message)
      end

      PayPeriod.find(@a.fetch(:period).id).update_columns(status: "calculated")
      CertifiedPayrollTimeEntry.find(added.id).destroy!
      expect(CertifiedPayrollTimeEntry.count).to eq(1)
    end
  end
end
