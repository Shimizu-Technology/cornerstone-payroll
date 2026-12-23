# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Company break types RLS isolation", :rls, type: :model do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:company_a) { create(:company, name: "Break Types RLS A") }
  let!(:company_b) { create(:company, name: "Break Types RLS B") }
  let!(:staff) { create(:user, company: company_a, role: :admin) }

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    enforce_as_runtime_role!
  end

  it "registers the table as direct-protected" do
    expect(RlsTables::RLS_PROTECTED_TABLES).to include("timekeeping_break_types")
  end

  it "saves break types as the runtime role and hides them from another company" do
    type_id = TenantScope.with_company(company_a.id) do
      Timekeeping::BreakTypes.save!(company: company_a, expected_version: 1, authorize: ->(_locked) { staff }, break_types: [
        { name: "Dinner", kind: "unpaid_meal", expected_minutes: 45, minimum_unpaid_minutes: 45 }
      ])
      TimekeepingBreakType.find_by!(company_id: company_a.id, name: "Dinner").id
    end

    TenantScope.with_company(company_b.id) do
      expect(TimekeepingBreakType.where(id: type_id)).to be_empty
      expect(TimekeepingBreakType.where(id: type_id).update_all(name: "Taken")).to eq(0)
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          TimekeepingBreakType.insert_all!([ { company_id: company_a.id, name: "Sneaky", kind: "paid_rest", paid: true,
            expected_minutes: 10, created_by_user_id: staff.id, created_at: Time.current, updated_at: Time.current } ])
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
    end

    expect { TimekeepingBreakType.limit(1).load }.to raise_error(TenantScope::MissingContextError, /timekeeping_break_types/)
  end
end
