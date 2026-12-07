# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261205212000_create_timekeeping_kiosk_tables")
require Rails.root.join("db/migrate/20261205212100_extend_timekeeping_clock_for_kiosk")
require Rails.root.join("db/migrate/20261205212200_bind_kiosk_work_choice_site_to_session")
require Rails.root.join("db/migrate/20261207100000_create_timekeeping_kiosk_lock_events")

RSpec.describe "Timekeeping kiosk rollback" do
  let(:organization) { create(:organization) }
  let(:company) do
    create(:company,
      organization: organization,
      name: "Kiosk Rollback Demo",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "kiosk-rollback-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "kiosk-rollback" })
  end
  let(:admin) { create(:user, role: :super_admin, organization: organization, company: company) }
  let(:migrations) do
    [
      CreateTimekeepingKioskLockEvents.new, BindKioskWorkChoiceSiteToSession.new,
      ExtendTimekeepingClockForKiosk.new, CreateTimekeepingKioskTables.new
    ]
  end

  def roll_back_kiosk_schema!
    ApplicationRecord.transaction(requires_new: true) do
      migrations.each { |migration| migration.suppress_messages { migration.down } }
      raise ActiveRecord::Rollback
    end
  end

  def kiosk_schema_intact?(connection)
    connection.table_exists?(:timekeeping_kiosk_lock_events) &&
      connection.column_exists?(:timekeeping_kiosk_devices, :pause_requires_manager) &&
      connection.foreign_key_exists?(:timekeeping_work_choice_records, name: :fk_tk_work_choice_records_kiosk_session_site) &&
      connection.column_exists?(:timekeeping_punches, :kiosk_device_id) &&
      connection.table_exists?(:timekeeping_kiosk_devices)
  end

  it "rolls back every kiosk step on an empty database" do
    ApplicationRecord.with_connection do |connection|
      ApplicationRecord.transaction(requires_new: true) do
        migrations.each { |migration| migration.suppress_messages { migration.down } }
        expect(connection.table_exists?(:timekeeping_kiosk_lock_events)).to be(false)
        expect(connection.table_exists?(:timekeeping_kiosk_devices)).to be(false)
        expect(connection.column_exists?(:timekeeping_punches, :kiosk_device_id)).to be(false)
        raise ActiveRecord::Rollback
      end
      expect(kiosk_schema_intact?(connection)).to be(true)
    end
  end

  # Spec 8.0 [R3-SF3]: each later rollback runs the guard after earlier ones
  # removed tables and columns, so it must skip them instead of raising
  # PG::UndefinedTable or PG::UndefinedColumn.
  it "runs every kiosk migration down and back up on an empty database" do
    ApplicationRecord.with_connection do |connection|
      ApplicationRecord.transaction(requires_new: true) do
        migrations.each do |migration|
          migration.suppress_messages { migration.down }
          expect { TimekeepingKioskGuards.refuse_retained_kiosk_state!(connection) }.not_to raise_error
        end
        migrations.reverse_each { |migration| migration.suppress_messages { migration.up } }
        expect(kiosk_schema_intact?(connection)).to be(true)
        expect(DatabaseIntegrity.verify!(connection)).to be(true)
        raise ActiveRecord::Rollback
      end
      expect(kiosk_schema_intact?(connection)).to be(true)
    end
  end

  it "rolls 20261205212100 down and up again after the lock events rollback removed its table" do
    ApplicationRecord.with_connection do |connection|
      ApplicationRecord.transaction(requires_new: true) do
        migrations.first(3).each { |migration| migration.suppress_messages { migration.down } }
        expect(connection.column_exists?(:timekeeping_punches, :kiosk_device_id)).to be(false)
        migrations.first(3).reverse_each { |migration| migration.suppress_messages { migration.up } }
        expect(kiosk_schema_intact?(connection)).to be(true)
        raise ActiveRecord::Rollback
      end
    end
  end

  it "refuses the first destructive step while an unpunched kiosk is retained, leaving every kiosk column and key" do
    auth = ->(_locked) { admin }
    TenantScope.with_company(company.id) do
      ModuleSwitch.turn_on_for_demo!(company, Timekeeping::Kiosk::SWITCH_KEY, actor: admin, expected_id: nil)
      site_id = Timekeeping::Assignments.new.create_site!(company: company, params: { name: "Clinic" }, authorize: auth)[:id]
      Timekeeping::Kiosk.new.create_device!(company: company, site_id: site_id, name: "Desk", authorize: auth)
    end

    ApplicationRecord.with_connection do |connection|
      [ migrations.first(1), migrations.drop(1).first(1) ].each do |steps|
        expect do
          ApplicationRecord.transaction(requires_new: true) do
            steps.each { |migration| migration.suppress_messages { migration.down } }
          end
        end.to raise_error(ActiveRecord::IrreversibleMigration, /kiosk history must be retained/)
        expect(kiosk_schema_intact?(connection)).to be(true)
      end
      expect { roll_back_kiosk_schema! }.to raise_error(ActiveRecord::IrreversibleMigration)
      expect(kiosk_schema_intact?(connection)).to be(true)
      TenantScope.with_company(company.id) do
        expect(TimekeepingKioskDevice.where(company_id: company.id).count).to eq(1)
      end
    end
  end
end
