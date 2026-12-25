# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261225120000_add_certified_payroll_portal_exports_module_switch_key")

RSpec.describe AddCertifiedPayrollPortalExportsModuleSwitchKey do
  let(:key) { ModuleSwitch::CERTIFIED_PAYROLL_PORTAL_EXPORTS_KEY }
  let(:def_sql) do
    <<~SQL
      SELECT pg_get_constraintdef(oid) FROM pg_constraint
      WHERE conrelid = 'company_module_switches'::regclass AND conname = 'company_module_switches_key_check'
    SQL
  end

  it "adds the portal exports key, validates it, reruns idempotently, and rolls back while preserving sibling keys" do
    ApplicationRecord.transaction(requires_new: true) do
      ApplicationRecord.with_connection do |connection|
        migration = described_class.new
        migration.suppress_messages { migration.down }
        expect(connection.select_value(def_sql)).not_to include(key)
        expect(connection.select_value(def_sql)).to include("payroll.certified_payroll'", "timekeeping.clock_rules")
        migration.suppress_messages { migration.down }

        migration.suppress_messages { migration.up }
        definition = connection.select_value(def_sql)
        expect(definition).to include(key, "payroll.certified_payroll'")
        expect(definition).not_to include("NOT VALID")
        migration.suppress_messages { migration.up }
        expect(connection.select_value(def_sql).scan(key).size).to eq(1)

        company = create(:company, organization: create(:organization), demo: true)
        actor = create(:user, company: company, role: "super_admin")
        CompanyModuleSwitch.create!(company: company, key: key, turned_on_by: actor, turned_on_at: Time.current, checks: [])
        expect do
          ApplicationRecord.transaction(requires_new: true) { migration.suppress_messages { migration.down } }
        end.to raise_error(ActiveRecord::IrreversibleMigration, /portal exports module history must be retained/)
        expect(connection.select_value(def_sql)).to include(key)
      end

      raise ActiveRecord::Rollback
    end
  end
end
