# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261218170000_add_timekeeping_clock_rules_module_switch_key")

RSpec.describe AddTimekeepingClockRulesModuleSwitchKey do
  let(:key) { ModuleSwitch::CLOCK_RULES_KEY }
  let(:def_sql) do
    <<~SQL
      SELECT pg_get_constraintdef(oid) FROM pg_constraint
      WHERE conrelid = 'company_module_switches'::regclass AND conname = 'company_module_switches_key_check'
    SQL
  end

  it "adds timekeeping.clock_rules, validates it, reruns idempotently, and rolls back while preserving sibling keys" do
    ApplicationRecord.transaction(requires_new: true) do
      ApplicationRecord.with_connection do |connection|
        migration = described_class.new
        migration.suppress_messages { migration.down }
        expect(connection.select_value(def_sql)).not_to include(key)
        expect(connection.select_value(def_sql)).to include("timekeeping.cutoff_controls", "timekeeping.phone_clock", "payroll.certified_payroll")
        # A second rollback finds nothing to remove.
        migration.suppress_messages { migration.down }

        migration.suppress_messages { migration.up }
        definition = connection.select_value(def_sql)
        expect(definition).to include(key, "timekeeping.cutoff_controls")
        expect(definition).not_to include("NOT VALID")
        migration.suppress_messages { migration.up }
        expect(connection.select_value(def_sql).scan(key).size).to eq(1)

        company = create(:company, organization: create(:organization))
        actor = create(:user, company: company, role: "super_admin")
        CompanyModuleSwitch.create!(company: company, key: key, turned_on_by: actor, turned_on_at: Time.current, checks: [])
        expect do
          ApplicationRecord.transaction(requires_new: true) { migration.suppress_messages { migration.down } }
        end.to raise_error(ActiveRecord::IrreversibleMigration, /Clock rules module history must be retained/)
        expect(connection.select_value(def_sql)).to include(key)
      end

      raise ActiveRecord::Rollback
    end
  end
end
