# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261208020000_create_timekeeping_cutoff_tables")
require Rails.root.join("db/migrate/20261208020100_add_timekeeping_cutoff_controls_module_switch_key")
require Rails.root.join("db/migrate/20261208080000_create_external_workforce_cutoff_carry")

# p3.06 (#879): the cutoff tables, their tenant policy, and the module switch key.
RSpec.describe "Timekeeping cutoff migrations" do
  let(:tables) { CreateTimekeepingCutoffTables::TABLES.map(&:to_s) }
  let(:key) { AddTimekeepingCutoffControlsModuleSwitchKey::CUTOFF_KEY }
  let(:definition_sql) do
    <<~SQL
      SELECT pg_get_constraintdef(oid) FROM pg_constraint
      WHERE conrelid = 'company_module_switches'::regclass AND conname = 'company_module_switches_key_check'
    SQL
  end

  def migrate(migration, direction)
    migration.suppress_messages { migration.public_send(direction) }
  end

  def key_definition(connection) = connection.select_value(definition_sql)

  describe CreateTimekeepingCutoffTables do
    [ false, true ].each do |enforced|
      it "drops and reinstalls the four tables under the tenant policy with enforcement #{enforced}" do
        ApplicationRecord.with_connection do |connection|
          if enforced
            connection.execute("ALTER TABLE non_employee_checks ENABLE ROW LEVEL SECURITY")
            connection.execute("ALTER TABLE non_employee_checks FORCE ROW LEVEL SECURITY")
          end

          # p3.15 adds columns to timekeeping_cutoff_events and a foreign key
          # onto it, so it comes off first and goes back on last.
          carry = CreateExternalWorkforceCutoffCarry.new
          migration = described_class.new
          migrate(carry, :down)
          migrate(migration, :down)
          expect(tables.none? { |table| connection.table_exists?(table) }).to be(true)

          migrate(migration, :up)
          migrate(carry, :up)
          expect(tables.all? { |table| connection.table_exists?(table) }).to be(true)
          expect(connection.columns(:timekeeping_cutoff_events).map(&:name)).to include("external_carry_record_id", "external_actor_label")
          expect(DatabaseIntegrity.verify!(connection)).to be(true)

          status = RlsDatabase.table_status(connection).index_by { |row| row.fetch("table") }
          tables.each do |table|
            expect(status.fetch(table)).to include("policy" => true, "enabled" => enforced, "forced" => enforced)
          end
        end
      end
    end

    it "keeps the once-only, notice and actor rules in the database" do
      ApplicationRecord.with_connection do |connection|
        names = tables.flat_map { |table| connection.check_constraints(table).map(&:name) }
        expect(names).to include(
          "tk_cutoffs_override_check", "tk_cutoff_events_request_check", "tk_cutoff_acks_actor_check", "tk_cutoff_reminders_sent_check"
        )
        indexes = tables.flat_map { |table| connection.indexes(table).select(&:unique).map(&:name) }
        expect(indexes).to include("idx_tk_cutoffs_pay_period", "idx_tk_cutoff_events_request", "idx_tk_cutoff_reminders_once")
      end
    end
  end

  describe AddTimekeepingCutoffControlsModuleSwitchKey do
    let(:migration) { described_class.new }

    it "adds and removes only its own key, keeping every sibling key" do
      ApplicationRecord.transaction(requires_new: true) do
        ApplicationRecord.with_connection do |connection|
          expect(key_definition(connection)).to include(key, "timekeeping.phone_clock", "hr.checklists")

          migrate(migration, :down)
          after_down = key_definition(connection)
          expect(after_down).not_to include(key)
          expect(after_down).to include("timekeeping.phone_clock", "hr.checklists")

          migrate(migration, :up)
          expect(key_definition(connection)).to include(key, "timekeeping.phone_clock", "hr.checklists")
          expect(key_definition(connection)).not_to include("NOT VALID")
        end
        raise ActiveRecord::Rollback
      end
    end

    it "keeps a key a concurrent migration added, on upgrade and on rollback" do
      ApplicationRecord.transaction(requires_new: true) do
        ApplicationRecord.with_connection do |connection|
          migrate(migration, :down)
          # Another branch's migration lands its own key between ours and the live constraint.
          keys = connection.select_value(definition_sql).scan(/'([a-z0-9_.]+)'/).flatten.uniq + [ "timekeeping.future_module" ]
          connection.remove_check_constraint(:company_module_switches, name: "company_module_switches_key_check")
          connection.add_check_constraint(
            :company_module_switches, "key IN (#{keys.map { |value| connection.quote(value) }.join(', ')})",
            name: "company_module_switches_key_check"
          )

          migrate(migration, :up)
          expect(key_definition(connection)).to include(key, "timekeeping.future_module", "timekeeping.phone_clock")

          migrate(migration, :down)
          after_down = key_definition(connection)
          expect(after_down).to include("timekeeping.future_module", "timekeeping.phone_clock")
          expect(after_down).not_to include(key)
        end
        raise ActiveRecord::Rollback
      end
    end

    it "refuses to roll back while any cutoff switch history exists, and rolls back once there is none" do
      ApplicationRecord.transaction(requires_new: true) do
        ApplicationRecord.with_connection do |connection|
          demo = create(:company, demo: true, payroll_environment: "live")
          actor = create(:user, company: demo, organization: demo.organization, role: "org_admin")
          TenantScope.with_company(demo.id) do
            ModuleSwitch.turn_on_for_demo!(demo, Timekeeping::Cutoff::PARENT_KEY, actor: actor, expected_id: nil)
            ModuleSwitch.turn_on_for_demo!(demo, key, actor: actor, expected_id: nil)
          end

          expect do
            ApplicationRecord.transaction(requires_new: true) { migrate(migration, :down) }
          end.to raise_error(ActiveRecord::IrreversibleMigration, /Cutoff controls module history must be retained/)
          expect(key_definition(connection)).to include(key)

          # Closing the switch keeps its history row, so rollback is still refused.
          TenantScope.with_company(demo.id) do
            open_switch = CompanyModuleSwitch.open.find_by!(company_id: demo.id, key: key)
            ModuleSwitch.turn_off!(demo, key, actor: actor, expected_id: open_switch.id, reason: "Pause")
          end
          expect do
            ApplicationRecord.transaction(requires_new: true) { migrate(migration, :down) }
          end.to raise_error(ActiveRecord::IrreversibleMigration, /Cutoff controls module history must be retained/)

          connection.execute("ALTER TABLE company_module_switches DISABLE TRIGGER company_module_switches_close_once")
          CompanyModuleSwitch.where(key: key).delete_all
          connection.execute("ALTER TABLE company_module_switches ENABLE TRIGGER company_module_switches_close_once")
          migrate(migration, :down)
          expect(key_definition(connection)).not_to include(key)
        end
        raise ActiveRecord::Rollback
      end
    end

    it "fails before any DDL on a missing or unrecognized key constraint" do
      ApplicationRecord.transaction(requires_new: true) do
        ApplicationRecord.with_connection do |connection|
          name = described_class::CONSTRAINT
          connection.remove_check_constraint(:company_module_switches, name: name)
          %i[up down].each do |direction|
            expect do
              ApplicationRecord.transaction(requires_new: true) { migrate(migration, direction) }
            end.to raise_error(ActiveRecord::IrreversibleMigration, /Missing #{name}/)
          end
          expect(key_definition(connection)).to be_nil

          connection.add_check_constraint(:company_module_switches, "key LIKE 'hr.%'", name: name)
          before = key_definition(connection)
          expect do
            ApplicationRecord.transaction(requires_new: true) { migrate(migration, :up) }
          end.to raise_error(ActiveRecord::IrreversibleMigration, /Unrecognized #{name}/)
          expect(key_definition(connection)).to eq(before)
        end
        raise ActiveRecord::Rollback
      end
    end
  end
end
