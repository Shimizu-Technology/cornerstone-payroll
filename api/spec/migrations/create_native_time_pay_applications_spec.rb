# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261207180000_create_native_time_pay_applications")

RSpec.describe CreateNativeTimePayApplications do
  include EnforcedRlsHelpers
  include NativeTimePayFixture
  include ActiveSupport::Testing::TimeHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let(:migration) { described_class.new }

  def schema_intact?
    connection.table_exists?(:native_time_pay_applications) && connection.table_exists?(:native_time_pay_authorizations) &&
      connection.check_constraints(:payroll_time_allocations).any? { |row| row.name == "payroll_time_allocations_native_clock_pair_check" }
  end

  it "rolls back to the narrower checks on an empty database and keeps the guards installable" do
    ApplicationRecord.transaction(requires_new: true) do
      migration.suppress_messages { migration.down }
      expect(connection.table_exists?(:native_time_pay_applications)).to be(false)
      ledger = connection.check_constraints(:payroll_time_allocations).find { |row| row.name == "payroll_time_allocations_ledger_check" }
      expect(ledger.expression).not_to include("native_clock")
      timekeeping = connection.check_constraints(:payroll_items).find { |row| row.name == "payroll_items_timekeeping_source_check" }
      expect(timekeeping.expression).not_to include("native_time")
      migration.suppress_messages { migration.up }
      expect(schema_intact?).to be(true)
      raise ActiveRecord::Rollback
    end
    expect(schema_intact?).to be(true)
    expect(DatabaseIntegrity.verify!(connection)).to be(true)
  end

  it "refuses to roll back while Payroll time pay evidence exists, including under a NOBYPASSRLS runtime role" do
    travel_to Time.find_zone!("Pacific/Guam").local(2026, 12, 20, 9)
    organization = create(:organization)
    company = native_pay_company!(organization: organization)
    admin = create(:user, role: :org_admin, organization: organization, company: company)
    native_pay_setup!(company, admin)
    authorize_native_pay!(company, admin)

    expect {
      ApplicationRecord.transaction(requires_new: true) { migration.suppress_messages { migration.down } }
    }.to raise_error(ActiveRecord::IrreversibleMigration, /must be retained/)
    expect(schema_intact?).to be(true)

    enforce_as_runtime_role!
    expect {
      ApplicationRecord.transaction(requires_new: true) { migration.suppress_messages { migration.down } }
    }.to raise_error(ActiveRecord::ActiveRecordError)
    TenantScope.as_system(reason: "Verify Payroll time evidence survived a refused rollback") do
      expect(schema_intact?).to be(true)
      expect(NativeTimePayAuthorization.where(company_id: company.id).count).to eq(1)
    end
  end
end
