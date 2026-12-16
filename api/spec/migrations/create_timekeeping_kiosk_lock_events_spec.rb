# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261207100000_create_timekeeping_kiosk_lock_events")

RSpec.describe CreateTimekeepingKioskLockEvents do
  let(:company) { create(:company) }
  let(:actor) { create(:user, company: company, organization: company.organization, role: "admin") }

  def record_company_unlock!
    TenantScope.with_company(company.id) do
      TimekeepingKioskLockEvent.create!(company_id: company.id, kind: "unlock", scope: "company", actor_user_id: actor.id,
        occurred_at: Time.current)
    end
  end

  def migrate(direction)
    migration = described_class.new
    migration.suppress_messages { migration.public_send(direction) }
  end

  def forced_rls!(connection)
    connection.execute("ALTER TABLE timekeeping_kiosk_lock_events ENABLE ROW LEVEL SECURITY")
    connection.execute("ALTER TABLE timekeeping_kiosk_lock_events FORCE ROW LEVEL SECURITY")
  end

  [ false, true ].each do |enforced|
    it "reverses and reinstalls the table, device columns, guards and tenant policy with enforcement #{enforced}" do
      ApplicationRecord.with_connection do |connection|
        if enforced
          connection.execute("ALTER TABLE non_employee_checks ENABLE ROW LEVEL SECURITY")
          connection.execute("ALTER TABLE non_employee_checks FORCE ROW LEVEL SECURITY")
        end

        migrate(:down)
        expect(connection.table_exists?(:timekeeping_kiosk_lock_events)).to be(false)
        expect(connection.column_exists?(:timekeeping_kiosk_devices, :consecutive_pin_failures)).to be(false)
        expect(connection.column_exists?(:timekeeping_kiosk_devices, :pin_retry_not_before)).to be(false)
        expect(connection.column_exists?(:timekeeping_kiosk_devices, :pause_requires_manager)).to be(false)
        expect(connection.check_constraints(:timekeeping_kiosk_devices).map(&:name)).not_to include("tk_kiosk_devices_consecutive_check")
        expect(connection.select_value("SELECT to_regprocedure('protect_timekeeping_kiosk_lock_events()')::text")).to be_nil

        migrate(:up)
        expect(connection.table_exists?(:timekeeping_kiosk_lock_events)).to be(true)
        expect(connection.check_constraints(:timekeeping_kiosk_lock_events).map(&:name)).to include(
          "tk_kiosk_lock_events_trigger_check", "tk_kiosk_lock_events_scope_device_check", "tk_kiosk_lock_events_pause_end_check"
        )
        expect(DatabaseIntegrity.verify!(connection)).to be(true)
        status = RlsDatabase.table_status(connection).index_by { |row| row.fetch("table") }
        expect(status.fetch("timekeeping_kiosk_lock_events")).to include("policy" => true, "enabled" => enforced, "forced" => enforced)
      end
    end
  end

  it "refuses to roll back once a lock event is recorded, even with RLS forced and no company scope set" do
    record_company_unlock!
    ApplicationRecord.with_connection do |connection|
      forced_rls!(connection)
      expect do
        ApplicationRecord.transaction(requires_new: true) do
          connection.execute("RESET app.current_company_id")
          migrate(:down)
        end
      end.to raise_error(ActiveRecord::IrreversibleMigration, /kiosk history must be retained/)
      expect(connection.table_exists?(:timekeeping_kiosk_lock_events)).to be(true)
      expect(connection.column_exists?(:timekeeping_kiosk_devices, :pause_requires_manager)).to be(true)
    end
  end

  # An owner the forced policy applies to sees no rows under another tenant's
  # scope and would drop the evidence. With row_security off it fails closed.
  it "turns row security off for its check, so an owner under the policy fails closed instead of seeing no rows" do
    record_company_unlock!
    ApplicationRecord.with_connection do |connection|
      forced_rls!(connection)
      role = "kiosk_lock_events_owner_#{SecureRandom.hex(4)}"
      connection.execute("CREATE ROLE #{role} NOLOGIN NOSUPERUSER NOBYPASSRLS")
      connection.execute("ALTER TABLE timekeeping_kiosk_lock_events OWNER TO #{role}")
      guarded = TimekeepingKioskGuards::KIOSK_TABLES + TimekeepingKioskGuards::KIOSK_EVIDENCE_TABLES
      connection.execute("GRANT SELECT, UPDATE ON #{guarded.join(', ')} TO #{role}")
      expect do
        ApplicationRecord.transaction(requires_new: true) do
          connection.execute("SET LOCAL app.current_company_id = '#{company.id + 1_000_000}'")
          connection.execute("SET LOCAL ROLE #{role}")
          expect(connection.select_value("SELECT count(*) FROM timekeeping_kiosk_lock_events WHERE company_id = #{company.id}")).to eq(0)
          migrate(:down)
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
      expect(connection.table_exists?(:timekeeping_kiosk_lock_events)).to be(true)
    end
  end

  it "rolls back an empty table under forced RLS" do
    ApplicationRecord.with_connection do |connection|
      forced_rls!(connection)
      migrate(:down)
      expect(connection.table_exists?(:timekeeping_kiosk_lock_events)).to be(false)
    end
  end
end
