# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261207130000_allow_kiosk_session_extension")
require Rails.root.join("db/migrate/20261207130100_add_renewal_reminders_to_kiosk_devices")

# p1.08 B4a migrations (spec 8.0, 8.1 M5 and M6; 11.3 B4a).
RSpec.describe "Kiosk session extension and renewal reminder migrations" do
  def migrate(migration, direction)
    migration.suppress_messages { migration.public_send(direction) }
  end

  def force_rls!(connection, *tables)
    tables.each do |table|
      connection.execute("ALTER TABLE #{table} ENABLE ROW LEVEL SECURITY")
      connection.execute("ALTER TABLE #{table} FORCE ROW LEVEL SECURITY")
    end
  end

  def check_definition(connection, table, name)
    connection.check_constraints(table).find { |constraint| constraint.name == name }&.expression
  end

  def session_function(connection)
    connection.select_value("SELECT prosrc FROM pg_proc WHERE proname = 'protect_timekeeping_kiosk_session_lifecycle'")
  end

  # A bare row with foreign keys and triggers off, so a guard can be tested
  # on an otherwise empty database.
  def insert_unchecked!(connection, table, columns)
    connection.execute("SET LOCAL session_replication_role = replica")
    names = columns.keys.join(", ")
    values = columns.values.map { |value| connection.quote(value) }.join(", ")
    connection.select_value("INSERT INTO #{table} (#{names}) VALUES (#{values}) RETURNING id")
  ensure
    connection.execute("SET LOCAL session_replication_role = origin")
  end

  def insert_session!(connection)
    insert_unchecked!(connection, :timekeeping_kiosk_sessions,
      company_id: 1, kiosk_device_id: 1, site_id: 1, clock_subject_id: 1, employee_id: 1, module_switch_id: 1,
      session_token_digest: "a" * 64, status: "active", started_at: "2026-12-08 00:00:00",
      expires_at: "2026-12-08 00:02:00", created_at: "2026-12-08 00:00:00", updated_at: "2026-12-08 00:00:00")
  end

  def insert_device!(connection)
    insert_unchecked!(connection, :timekeeping_kiosk_devices,
      company_id: 1, site_id: 1, module_switch_id: 1, name: "Desk", status: "pending_pairing",
      pairing_code_digest: "b" * 64, pairing_expires_at: "2026-12-08 00:15:00", created_by_user_id: 1,
      created_at: "2026-12-08 00:00:00", updated_at: "2026-12-08 00:00:00")
  end

  def move_expiry!(connection, id, expires_at)
    ApplicationRecord.transaction(requires_new: true) do
      connection.execute("UPDATE timekeeping_kiosk_sessions SET expires_at = #{connection.quote(expires_at)} WHERE id = #{Integer(id)}")
    end
  end

  def expect_refused_without_company_scope(connection, migration)
    expect do
      ApplicationRecord.transaction(requires_new: true) do
        connection.execute("RESET app.current_company_id")
        migrate(migration, :down)
      end
    end.to raise_error(ActiveRecord::IrreversibleMigration, /kiosk history must be retained/)
  end

  def expect_owner_under_forced_rls_fails_closed(connection, table, migration)
    role = "kiosk_b4a_owner_#{SecureRandom.hex(4)}"
    connection.execute("CREATE ROLE #{role} NOLOGIN NOSUPERUSER NOBYPASSRLS")
    connection.execute("ALTER TABLE #{table} OWNER TO #{role}")
    guarded = TimekeepingKioskGuards::KIOSK_TABLES + TimekeepingKioskGuards::KIOSK_EVIDENCE_TABLES
    connection.execute("GRANT SELECT, UPDATE ON #{guarded.join(', ')} TO #{role}")
    expect do
      ApplicationRecord.transaction(requires_new: true) do
        connection.execute("SET LOCAL app.current_company_id = '999999999'")
        connection.execute("SET LOCAL ROLE #{role}")
        expect(connection.select_value("SELECT count(*) FROM #{table}")).to eq(0)
        migrate(migration, :down)
      end
    end.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
  end

  after { TimekeepingKioskDevice.reset_column_information }

  describe AllowKioskSessionExtension do
    it "runs down and up on an empty database, swapping the trigger and the window check" do
      ApplicationRecord.with_connection do |connection|
        force_rls!(connection, "timekeeping_kiosk_sessions", "timekeeping_kiosk_devices")
        migrate(described_class.new, :down)
        expect(check_definition(connection, :timekeeping_kiosk_sessions, "tk_kiosk_sessions_window_check")).to eq("expires_at > started_at")
        expect(check_definition(connection, :timekeeping_kiosk_sessions, "tk_kiosk_sessions_expiry_window_check")).to be_nil
        expect(session_function(connection)).to include("NEW.started_at, NEW.expires_at, NEW.created_at")
        expect(session_function(connection)).not_to include("can only move forward")

        # Rolled back, an expiry is immutable again.
        id = insert_session!(connection)
        expect { move_expiry!(connection, id, "2026-12-08 00:03:00") }
          .to raise_error(ActiveRecord::StatementInvalid, /session identity is immutable/)
        connection.execute("SET LOCAL session_replication_role = replica")
        connection.execute("DELETE FROM timekeeping_kiosk_sessions WHERE id = #{Integer(id)}")
        connection.execute("SET LOCAL session_replication_role = origin")

        migrate(described_class.new, :up)
        expect(check_definition(connection, :timekeeping_kiosk_sessions, "tk_kiosk_sessions_window_check")).to be_nil
        expect(check_definition(connection, :timekeeping_kiosk_sessions, "tk_kiosk_sessions_expiry_window_check"))
          .to include("expires_at > started_at").and include("15")
        expect(session_function(connection)).to include("can only move forward")
        expect(connection.select_value(<<~SQL)).to be(true)
          SELECT convalidated FROM pg_constraint WHERE conname = 'tk_kiosk_sessions_expiry_window_check'
        SQL
        # M8 (p1.08 B4b) replaces the function again, adding the commit grant.
        connection.execute(TimekeepingKioskGuards.session_lifecycle_sql(extension: true, grant: true))
        expect(DatabaseIntegrity.verify!(connection)).to be(true)
      end
    end

    it "never reads the wall clock in the trigger" do
      ApplicationRecord.with_connection do |connection|
        expect(session_function(connection)).not_to match(/now\(\)|clock_timestamp|current_timestamp|localtimestamp|statement_timestamp/i)
      end
    end

    # The allowed moves are proven on real sessions in
    # spec/requests/timekeeping_kiosk_session_extension_spec.rb; this bare row
    # has no parents, so only refusals (raised before any key check) run here.
    it "refuses moving an active session's expiry backward or past 15 minutes from start" do
      ApplicationRecord.with_connection do |connection|
        id = insert_session!(connection)
        expect { move_expiry!(connection, id, "2026-12-08 00:01:59") }
          .to raise_error(ActiveRecord::StatementInvalid, /can only move forward, up to 15 minutes/)
        expect { move_expiry!(connection, id, "2026-12-08 00:15:00.000001") }
          .to raise_error(ActiveRecord::StatementInvalid, /can only move forward, up to 15 minutes/)
      end
    end

    it "refuses to roll back while a kiosk session is retained, with RLS forced and no company scope set" do
      ApplicationRecord.with_connection do |connection|
        insert_session!(connection)
        force_rls!(connection, "timekeeping_kiosk_sessions")
        expect_refused_without_company_scope(connection, described_class.new)
        expect(check_definition(connection, :timekeeping_kiosk_sessions, "tk_kiosk_sessions_expiry_window_check")).to be_present
      end
    end

    it "turns row security off for its checks, so a non-superuser owner under forced RLS fails closed" do
      ApplicationRecord.with_connection do |connection|
        insert_session!(connection)
        force_rls!(connection, "timekeeping_kiosk_sessions")
        expect_owner_under_forced_rls_fails_closed(connection, "timekeeping_kiosk_sessions", described_class.new)
        expect(check_definition(connection, :timekeeping_kiosk_sessions, "tk_kiosk_sessions_expiry_window_check")).to be_present
      end
    end
  end

  describe AddRenewalRemindersToKioskDevices do
    it "runs down and up on an empty database" do
      ApplicationRecord.with_connection do |connection|
        force_rls!(connection, "timekeeping_kiosk_devices")
        migrate(described_class.new, :down)
        expect(connection.column_exists?(:timekeeping_kiosk_devices, :renewal_7d_reminded_at)).to be(false)
        expect(connection.column_exists?(:timekeeping_kiosk_devices, :renewal_1d_reminded_at)).to be(false)
        migrate(described_class.new, :up)
        expect(connection.column_exists?(:timekeeping_kiosk_devices, :renewal_7d_reminded_at, :datetime)).to be(true)
        expect(connection.column_exists?(:timekeeping_kiosk_devices, :renewal_1d_reminded_at, :datetime)).to be(true)
      end
    end

    it "refuses to roll back while a kiosk device is retained, with RLS forced and no company scope set" do
      ApplicationRecord.with_connection do |connection|
        insert_device!(connection)
        force_rls!(connection, "timekeeping_kiosk_devices")
        expect_refused_without_company_scope(connection, described_class.new)
        expect(connection.column_exists?(:timekeeping_kiosk_devices, :renewal_1d_reminded_at)).to be(true)
      end
    end

    it "turns row security off for its checks, so a non-superuser owner under forced RLS fails closed" do
      ApplicationRecord.with_connection do |connection|
        insert_device!(connection)
        force_rls!(connection, "timekeeping_kiosk_devices")
        expect_owner_under_forced_rls_fails_closed(connection, "timekeeping_kiosk_devices", described_class.new)
        expect(connection.column_exists?(:timekeeping_kiosk_devices, :renewal_1d_reminded_at)).to be(true)
      end
    end
  end
end
