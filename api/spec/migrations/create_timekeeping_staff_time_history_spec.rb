# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261207170000_create_timekeeping_staff_time_history")

RSpec.describe CreateTimekeepingStaffTimeHistory do
  let(:migration) { described_class.new }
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
end
