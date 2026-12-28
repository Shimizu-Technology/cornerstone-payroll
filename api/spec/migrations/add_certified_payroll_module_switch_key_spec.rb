# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261212100000_add_certified_payroll_module_switch_key")
require Rails.root.join("db/migrate/20261212100050_validate_certified_payroll_module_switch_key")

RSpec.describe AddCertifiedPayrollModuleSwitchKey do
  let(:key) { ModuleSwitch::CERTIFIED_PAYROLL_KEY }
  let(:def_sql) do
    <<~SQL
      SELECT pg_get_constraintdef(oid) FROM pg_constraint
      WHERE conrelid = 'company_module_switches'::regclass AND conname = 'company_module_switches_key_check'
    SQL
  end

  it "adds payroll.certified_payroll NOT VALID, validates it, and rolls back while preserving sibling keys" do
    ApplicationRecord.transaction(requires_new: true) do
      ApplicationRecord.with_connection do |connection|
        add_key = described_class.new
        validate_key = ValidateCertifiedPayrollModuleSwitchKey.new
        validate_key.suppress_messages { validate_key.down }
        add_key.suppress_messages { add_key.down }
        expect(connection.select_value(def_sql)).not_to include("'#{key}'::") # the child key contains this one as a prefix
        expect(connection.select_value(def_sql)).to include("company.website.publishing", "timekeeping.phone_clock")

        add_key.suppress_messages { add_key.up }
        expect(connection.select_value(def_sql)).to include(key, "company.website.publishing").and end_with("NOT VALID")
        validate_key.suppress_messages { validate_key.up }
        expect(connection.select_value(def_sql)).to include(key).and(satisfy { |definition| !definition.include?("NOT VALID") })

        company = create_live_demo_company(organization: create(:organization))
        actor = create(:user, company: company, role: "super_admin")
        ModuleSwitch.turn_on_for_demo!(company, key, actor: actor, expected_id: nil,
          checks: ModuleSwitch::CHECKS.fetch(key).transform_values { "Verified fixture" })
        [ validate_key, add_key ].each do |migration|
          expect do
            ApplicationRecord.transaction(requires_new: true) { migration.suppress_messages { migration.down } }
          end.to raise_error(ActiveRecord::IrreversibleMigration, /Certified payroll module history must be retained/)
        end
        expect(connection.select_value(def_sql)).to include(key)

        # A missing or unrecognized constraint is refused before any DDL.
        connection.remove_check_constraint(:company_module_switches, name: "company_module_switches_key_check")
        connection.add_check_constraint(:company_module_switches, "key LIKE 'hr.%'", name: "company_module_switches_key_check", validate: false)
        [ add_key, validate_key ].each do |migration|
          expect do
            ApplicationRecord.transaction(requires_new: true) { migration.suppress_messages { migration.up } }
          end.to raise_error(ActiveRecord::IrreversibleMigration, /Unrecognized company_module_switches_key_check/)
        end
      end

      raise ActiveRecord::Rollback
    end
  end
end
