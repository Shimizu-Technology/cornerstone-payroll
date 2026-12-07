# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261207170000_create_timekeeping_staff_time_history")

RSpec.describe CreateTimekeepingStaffTimeHistory do
  include EnforcedRlsHelpers

  let(:migration) { described_class.new }
  let(:connection) { ApplicationRecord.connection }
  let(:tables) { described_class::TABLES }
  let(:organization) { create(:organization) }
  let(:company) { demo_company_for(organization, "sth-migration") }
  let(:admin) { create(:user, role: :org_admin, organization: organization, company: company) }

  def schema_intact?(connection)
    tables.all? { |table| connection.table_exists?(table) }
  end

  it "rolls back cleanly while nothing has been imported, and can be reapplied with its guards and policies" do
    ApplicationRecord.with_connection do |connection|
      ApplicationRecord.transaction(requires_new: true) do
        migration.suppress_messages { migration.down }
        expect(tables.none? { |table| connection.table_exists?(table) }).to be(true)
        expect(connection.select_value("SELECT to_regproc('prevent_timekeeping_history_evidence_mutation')")).to be_nil

        migration.suppress_messages { migration.up }
        expect(schema_intact?(connection)).to be(true)
        policies = connection.select_values("SELECT tablename FROM pg_policies WHERE policyname = 'company_isolation' AND tablename LIKE 'timekeeping_history_%'")
        expect(policies).to match_array(tables)
        expect { DatabaseIntegrity.verify!(connection) }.not_to raise_error
        raise ActiveRecord::Rollback
      end
      expect(schema_intact?(connection)).to be(true)
    end
  end

  it "refuses to roll back once history has been imported, keeping every table" do
    refresh_practice_choices!(company)
    import_history!(company, admin, *history_export([ history_chunk("mig-1", 0, entries: [ history_entry(1) ]) ], export_id: "mig-1"))

    ApplicationRecord.with_connection do |connection|
      expect do
        ApplicationRecord.transaction(requires_new: true) { migration.suppress_messages { migration.down } }
      end.to raise_error(ActiveRecord::IrreversibleMigration, /history must be retained/)
      expect(schema_intact?(connection)).to be(true)
    end
  end

  # Under FORCE RLS a role without BYPASSRLS sees no rows outside a tenant, so
  # "nothing imported" read that way would be a false answer and the history
  # would be dropped. The rollback reads with row_security off, which such a
  # role is refused by the database (or by the app's tenant-context guard
  # first, which this example also runs under), so it stops instead of guessing.
  it "refuses to roll back as a NOSUPERUSER NOBYPASSRLS role, which can't see every company's history", :rls do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    refresh_practice_choices!(company)
    import_history!(company, admin, *history_export([ history_chunk("mig-rls", 0, entries: [ history_entry(1) ]) ], export_id: "mig-rls"))
    enforce_as_runtime_role!

    expect(connection.select_rows("SELECT rolsuper, rolbypassrls FROM pg_roles WHERE rolname = current_user")).to eq([ [ false, false ] ])
    expect do
      ApplicationRecord.transaction(requires_new: true) { migration.suppress_messages { migration.down } }
    end.to raise_error { |error|
      expect(error).to be_a(ActiveRecord::StatementInvalid).or be_a(TenantScope::MissingContextError)
      expect(error).not_to be_a(ActiveRecord::IrreversibleMigration)
    }
    expect(schema_intact?(connection)).to be(true)
  end
end
