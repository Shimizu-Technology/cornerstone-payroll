# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Final pay rehearsal RLS isolation (p3.11)", :rls, type: :model do
  include EnforcedRlsHelpers
  include NativeTimePayFixture
  include FinalPayRehearsalFixture
  include ActiveSupport::Testing::TimeHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:org_a) { create(:organization, slug: "final-pay-rls-a-#{SecureRandom.hex(4)}") }
  let!(:org_b) { create(:organization, slug: "final-pay-rls-b-#{SecureRandom.hex(4)}") }
  let!(:company_a) { native_pay_company!(organization: org_a) }
  let!(:company_b) { native_pay_company!(organization: org_b, name: "Other Demo Kitchen") }
  let!(:admin_a) { create(:user, role: :org_admin, organization: org_a, company: company_a, name: "Admin A") }
  let!(:admin_b) { create(:user, role: :org_admin, organization: org_b, company: company_b, name: "Admin B") }
  let!(:verification_tables) { ensure_verified_test_tax_years(2026) }

  before do
    travel_to Time.find_zone!("Pacific/Guam").local(2026, 12, 20, 9)
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
  end

  it "registers both tables as company-protected with their evidence guards and policies" do
    %w[timekeeping_final_pay_rehearsals timekeeping_final_pay_rehearsal_events].each do |table|
      expect(RlsTables::RLS_PROTECTED_TABLES).to include(table)
      expect(RlsTables::RLS_PARENT_PROTECTED_TABLES).not_to have_key(table)
    end
    expect(DatabaseIntegrity.snapshot_sql).to include("final_pay_rehearsals_demo_only", "final_pay_rehearsals_keep_evidence",
      "final_pay_rehearsals_no_truncate", "final_pay_rehearsal_events_append_only", "final_pay_rehearsal_events_no_truncate")
    TenantScope.as_system(reason: "Verify final pay rehearsal RLS policies") do
      RlsDatabase.install!(connection)
      expect(RlsDatabase.policy_mismatches(connection, %w[timekeeping_final_pay_rehearsals timekeeping_final_pay_rehearsal_events])).to be_empty
    end
  end

  it "isolates rehearsals and events by company under payroll_app NOBYPASSRLS and keeps them as evidence" do
    enforce_as_runtime_role!
    rehearsal = final_pay_rehearsal!(company_a, admin_a)
    event = TenantScope.with_company(company_a.id) { rehearsal.events.first }

    TenantScope.with_company(company_b.id) do
      expect(TimekeepingFinalPayRehearsal.count).to eq(0)
      expect(TimekeepingFinalPayRehearsalEvent.count).to eq(0)
      expect(TimekeepingFinalPayRehearsal.find_by(id: rehearsal.id)).to be_nil
    end

    TenantScope.with_company(company_a.id) do
      expect(TimekeepingFinalPayRehearsal.count).to eq(1)
      expect(TimekeepingFinalPayRehearsalEvent.count).to eq(1)
      expect {
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute("UPDATE timekeeping_final_pay_rehearsals SET earned_gross_cents = 9 WHERE id = #{rehearsal.id}")
        end
      }.to raise_error(ActiveRecord::StatementInvalid, /kept as evidence|calculation facts/)
      expect {
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute("DELETE FROM timekeeping_final_pay_rehearsal_events WHERE id = #{event.id}")
        end
      }.to raise_error(ActiveRecord::StatementInvalid, /append-only/)
    end

    row = TenantScope.with_company(company_a.id) { TimekeepingFinalPayRehearsal.find(rehearsal.id) }
    expect {
      TenantScope.with_company(company_b.id) do
        TimekeepingFinalPayRehearsal.transaction(requires_new: true) do
          TimekeepingFinalPayRehearsal.insert_all!([ row.attributes.except("id").merge("company_id" => company_a.id) ])
        end
      end
    }.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
  end
end
