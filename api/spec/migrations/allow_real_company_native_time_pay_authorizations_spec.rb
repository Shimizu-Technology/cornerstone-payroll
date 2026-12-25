# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261215120000_allow_real_company_native_time_pay_authorizations")

RSpec.describe AllowRealCompanyNativeTimePayAuthorizations do
  include EnforcedRlsHelpers
  include NativeTimePayFixture
  include ActiveSupport::Testing::TimeHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let(:migration) { described_class.new }
  let(:organization) { create(:organization) }
  let(:demo) { native_pay_company!(organization: organization) }
  let(:real) { create(:company, organization: organization, name: "Real Live Co", payroll_environment: "live") }
  let(:admin) { create(:user, role: :org_admin, organization: organization, company: real) }

  around do |example|
    travel_to(Time.find_zone!("Pacific/Guam").local(2026, 12, 20, 9)) { example.run }
  end

  def triggers_on_authorizations
    connection.select_values(<<~SQL.squish)
      SELECT t.tgname
      FROM pg_trigger t
      JOIN pg_class c ON c.oid = t.tgrelid
      JOIN pg_namespace n ON n.oid = c.relnamespace
      WHERE n.nspname = current_schema()
        AND c.relname = 'native_time_pay_authorizations'
        AND NOT t.tgisinternal
      ORDER BY t.tgname
    SQL
  end

  def in_savepoint(&block)
    ApplicationRecord.transaction(requires_new: true, &block)
  end

  def insert_raw_authorization!(company)
    authorization = NativeTimePayAuthorization.new(
      company: company,
      starts_on: Date.new(2026, 12, 6),
      reason: "Raw DB insert authorization for migration spec",
      authorized_by: admin,
      authorized_at: Time.current
    )
    authorization.save!(validate: false)
    authorization
  end

  it "replaces the demo-only trigger with the operating-company guard, preserves retention triggers, and keeps the expected RLS count" do
    expect(triggers_on_authorizations).to include(
      NativeTimePayGuards::OPERATING_COMPANY_TRIGGER,
      "native_time_pay_authorizations_revoke_only",
      "native_time_pay_authorizations_no_truncate"
    )
    expect(triggers_on_authorizations).not_to include(NativeTimePayGuards::DEMO_ONLY_TRIGGER)
    expect(DatabaseIntegrity.verify!(connection)).to be(true)
    expect(RlsTables::RLS_PROTECTED_TABLES.size + RlsTables::RLS_PARENT_PROTECTED_TABLES.size).to eq(EXPECTED_PAYROLL_RLS_TABLES)
  end

  it "reversibly rolls back when only demo authorizations exist, then migrates back up cleanly" do
    native_pay_setup!(demo, admin)
    authorize_native_pay!(demo, admin)

    # Active real company insert works under `up`.
    in_savepoint do
      expect { insert_raw_authorization!(real) }.not_to raise_error
      raise ActiveRecord::Rollback
    end

    # Roll back while only a demo authorization exists: succeeds and restores demo-only trigger.
    in_savepoint do
      migration.suppress_messages { migration.down }
      expect(triggers_on_authorizations).to include(NativeTimePayGuards::DEMO_ONLY_TRIGGER)
      expect(triggers_on_authorizations).not_to include(NativeTimePayGuards::OPERATING_COMPANY_TRIGGER)

      expect { in_savepoint { insert_raw_authorization!(real) } }
        .to raise_error(ActiveRecord::CheckViolation, /demo company/)

      # Migrating back up restores the operating-company guard cleanly.
      migration.suppress_messages { migration.up }
      expect(triggers_on_authorizations).to include(NativeTimePayGuards::OPERATING_COMPANY_TRIGGER)
      expect(triggers_on_authorizations).not_to include(NativeTimePayGuards::DEMO_ONLY_TRIGGER)
      expect { in_savepoint { insert_raw_authorization!(real) } }.not_to raise_error
      raise ActiveRecord::Rollback
    end

    expect(DatabaseIntegrity.verify!(connection)).to be(true)
  end

  it "refuses to roll back once any non-demo authorization exists (including under a NOBYPASSRLS runtime role)" do
    insert_raw_authorization!(real)

    expect {
      in_savepoint { migration.suppress_messages { migration.down } }
    }.to raise_error(ActiveRecord::IrreversibleMigration, /non-demo/)
    expect(triggers_on_authorizations).to include(NativeTimePayGuards::OPERATING_COMPANY_TRIGGER)

    enforce_as_runtime_role!
    expect(NativeTimePayGuards).not_to receive(:authorization_insert_guard_sql)
    expect {
      in_savepoint { migration.suppress_messages { migration.down } }
    }.to raise_error(ActiveRecord::StatementInvalid) { |error|
      expect(error.cause).to be_a(PG::InsufficientPrivilege)
    }
    TenantScope.as_system(reason: "Verify real authorization survived a refused rollback") do
      expect(NativeTimePayAuthorization.where(company_id: real.id).count).to eq(1)
      expect(triggers_on_authorizations).to include(NativeTimePayGuards::OPERATING_COMPANY_TRIGGER)
    end
  end

  it "refuses practice copies, inactive companies, and archived live companies at the database layer while allowing active real and demo companies" do
    practice_copy = create(:company, organization: organization, name: "Real Live Sandbox",
      payroll_environment: "migration_rehearsal", test_workspace_purpose: "sandbox",
      migration_rehearsal_status: "ready", migration_source_company: real)
    inactive = create(:company, organization: organization, name: "Suspended Real Co",
      payroll_environment: "live", active: false)
    archived = create(:company, organization: organization, name: "Archived Real Co",
      payroll_environment: "live", active: true)
    archived.update_columns(test_workspace_archived_at: 1.day.ago)

    expect { in_savepoint { insert_raw_authorization!(practice_copy) } }
      .to raise_error(ActiveRecord::CheckViolation, /active operating company/)
    expect { in_savepoint { insert_raw_authorization!(inactive) } }
      .to raise_error(ActiveRecord::CheckViolation, /active operating company/)
    expect { in_savepoint { insert_raw_authorization!(archived) } }
      .to raise_error(ActiveRecord::CheckViolation, /active operating company/)

    expect { in_savepoint { insert_raw_authorization!(real) } }.not_to raise_error
    expect { in_savepoint { insert_raw_authorization!(demo) } }.not_to raise_error
  end
end
