# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Payroll time pay RLS isolation (p2.11)", :rls, type: :model do
  include EnforcedRlsHelpers
  include NativeTimePayFixture
  include ActiveSupport::Testing::TimeHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:org_a) { create(:organization, slug: "native-pay-rls-a-#{SecureRandom.hex(4)}") }
  let!(:org_b) { create(:organization, slug: "native-pay-rls-b-#{SecureRandom.hex(4)}") }
  let!(:company_a) { native_pay_company!(organization: org_a) }
  let!(:company_b) { native_pay_company!(organization: org_b, name: "Other Demo Kitchen") }
  let!(:admin_a) { create(:user, role: :org_admin, organization: org_a, company: company_a, name: "Admin A") }
  let!(:setup_a) { native_pay_setup!(company_a, admin_a) }
  let!(:employee_a) { native_pay_employee!(company_a, admin_a, setup_a[:group], first_name: "Ana") }
  let!(:verification_tables) { ensure_verified_test_tax_years(2026) }

  before do
    travel_to Time.find_zone!("Pacific/Guam").local(2026, 12, 20, 9)
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
  end

  it "registers both tables as company-protected with their evidence guards" do
    %w[native_time_pay_applications native_time_pay_authorizations].each do |table|
      expect(RlsTables::RLS_PROTECTED_TABLES).to include(table)
      expect(RlsTables::RLS_PARENT_PROTECTED_TABLES).not_to have_key(table)
    end
    expect(DatabaseIntegrity.snapshot_sql).to include("native_time_pay_applications_append_only",
      "native_time_pay_applications_no_truncate", "native_time_pay_authorizations_revoke_only",
      "native_time_pay_authorizations_no_truncate", "payroll_time_allocations_native_clock_guard")
    TenantScope.as_system(reason: "Verify Payroll time pay RLS policies") do
      RlsDatabase.install!(connection)
      expect(RlsDatabase.policy_mismatches(connection, %w[native_time_pay_applications native_time_pay_authorizations])).to be_empty
    end
  end

  it "isolates authorizations and applications by company under payroll_app NOBYPASSRLS and keeps them as evidence" do
    enforce_as_runtime_role!
    approved_native_shifts!(company: company_a, employee: employee_a, admin: admin_a, setup: setup_a,
      dates: (7..11).map { |day| Date.new(2026, 12, day) })
    authorization = authorize_native_pay!(company_a, admin_a)
    period = native_pay_period!(company_a)
    application = apply_native_time!(period, admin_a).application

    TenantScope.with_company(company_b.id) do
      expect(NativeTimePayAuthorization.count).to eq(0)
      expect(NativeTimePayApplication.count).to eq(0)
      expect(NativeTimePayApplication.find_by(id: application.id)).to be_nil
    end

    TenantScope.with_company(company_a.id) do
      expect(NativeTimePayAuthorization.count).to eq(1)
      expect(NativeTimePayApplication.count).to eq(1)
      expect {
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute("UPDATE native_time_pay_applications SET employee_count = 9 WHERE id = #{application.id}")
        end
      }.to raise_error(ActiveRecord::StatementInvalid, /append-only/)
      expect {
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute("UPDATE native_time_pay_authorizations SET starts_on = '2026-01-01' WHERE id = #{authorization.id}")
        end
      }.to raise_error(ActiveRecord::StatementInvalid, /kept as evidence/)
      expect {
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute("DELETE FROM native_time_pay_authorizations WHERE id = #{authorization.id}")
        end
      }.to raise_error(ActiveRecord::StatementInvalid, /kept as evidence/)
    end

    row = TenantScope.with_company(company_a.id) { NativeTimePayAuthorization.find(authorization.id) }
    expect {
      TenantScope.with_company(company_b.id) do
        NativeTimePayAuthorization.transaction(requires_new: true) do
          NativeTimePayAuthorization.insert_all!([ row.attributes.except("id").merge("company_id" => company_a.id) ])
        end
      end
    }.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
  end
end
