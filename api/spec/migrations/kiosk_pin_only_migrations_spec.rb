# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261207110000_create_timekeeping_kiosk_settings")
require Rails.root.join("db/migrate/20261207110100_add_pin_lookup_digest_to_kiosk_credentials")
require Rails.root.join("db/migrate/20261207110200_index_kiosk_credentials_pin_lookup")
require Rails.root.join("db/migrate/20261211001000_add_pairing_duration_days_to_timekeeping_kiosk_settings")

# p1.08 B2 migrations (spec 8.0, 8.1 M1, M2a, M2b).
RSpec.describe "Kiosk PIN-only migrations" do
  let(:organization) { create(:organization) }
  let(:company) do
    create(:company, organization: organization, name: "PIN Migration Demo", payroll_environment: "live", demo: true,
      subdomain_slug: "pin-migration-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "pin-migration" })
  end
  let(:admin) { create(:user, role: :super_admin, organization: organization, company: company) }

  def migrate(migration, direction)
    migration.suppress_messages { migration.public_send(direction) }
  end

  def force_rls!(connection, *tables)
    tables.each do |table|
      connection.execute("ALTER TABLE #{table} ENABLE ROW LEVEL SECURITY")
      connection.execute("ALTER TABLE #{table} FORCE ROW LEVEL SECURITY")
    end
  end

  def credential_for!(target_company)
    employee = TenantScope.with_company(target_company.id) { create(:employee, company: target_company, department: nil) }
    TenantScope.with_company(target_company.id) do
      subject = TimekeepingClockSubject.create!(company: target_company, employee: employee, subject_kind: "employee")
      TimekeepingKioskWorkerCredential.create!(company: target_company, clock_subject: subject, employee: employee,
        worker_code: "1101", pin_verifier: Timekeeping::KioskPinVerifier.hash_pin("2468"), status: "active",
        configured_by_user: admin, configured_at: Time.current)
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

  after do
    TimekeepingKioskSetting.reset_column_information
    TimekeepingKioskWorkerCredential.reset_column_information
  end

  describe CreateTimekeepingKioskSettings do
    [ false, true ].each do |enforced|
      it "reverses and reinstalls the table, identity guard and tenant policy with enforcement #{enforced}" do
        ApplicationRecord.with_connection do |connection|
          force_rls!(connection, "non_employee_checks") if enforced

          migrate(described_class.new, :down)
          expect(connection.table_exists?(:timekeeping_kiosk_settings)).to be(false)
          expect(connection.select_value("SELECT to_regprocedure('protect_timekeeping_kiosk_settings()')::text")).to be_nil

          migrate(described_class.new, :up)
          expect(connection.check_constraints(:timekeeping_kiosk_settings).map(&:name)).to contain_exactly(
            "tk_kiosk_settings_mode_check", "tk_kiosk_settings_pin_length_check", "tk_kiosk_settings_break_types_check"
          )
          expect(connection.index_exists?(:timekeeping_kiosk_settings, :company_id, unique: true)).to be(true)
          expect(DatabaseIntegrity.verify!(connection)).to be(true)
          status = RlsDatabase.table_status(connection).index_by { |row| row.fetch("table") }
          expect(status.fetch("timekeeping_kiosk_settings")).to include("policy" => true, "enabled" => enforced, "forced" => enforced)
        end
      end
    end

    it "gives companies that already have kiosk credentials worker number + PIN, read under forced RLS with no scope" do
      ApplicationRecord.with_connection do |connection|
        migrate(described_class.new, :down)
        with_credentials = credential_for!(company).company
        without = create(:company, organization: organization, name: "No Kiosk Yet", payroll_environment: "live", demo: true,
          subdomain_slug: "pin-migration-none-#{SecureRandom.hex(3)}",
          test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "pin-migration-none" })
        force_rls!(connection, "timekeeping_kiosk_worker_credentials")
        connection.execute("RESET app.current_company_id")
        row_security = connection.select_value("SHOW row_security")

        migrate(described_class.new, :up)
        rows = connection.select_rows("SELECT company_id, identification_mode, pin_length, break_types::text FROM timekeeping_kiosk_settings")
        expect(rows).to eq([ [ with_credentials.id, "worker_code_and_pin", 6, "{paid_rest,unpaid_meal}" ] ])
        expect(connection.select_value("SHOW row_security")).to eq(row_security)
        # Re-apply p1.17's column migration before loading through TimekeepingKioskSetting.
        migrate(AddPairingDurationDaysToTimekeepingKioskSettings.new, :up)
        TimekeepingKioskSetting.reset_column_information
        TenantScope.with_company(without.id) do
          expect(Timekeeping::KioskSettings.for(without).identification_mode).to eq("pin_only")
        end
        TenantScope.with_company(with_credentials.id) do
          expect(Timekeeping::KioskSettings.for(with_credentials)).to have_attributes(identification_mode: "worker_code_and_pin",
            persisted: true)
        end
      end
    end

    it "refuses to roll back once a company has a settings row, even with RLS forced and no company scope set" do
      TenantScope.with_company(company.id) { TimekeepingKioskSetting.create!(company: company, identification_mode: "pin_only") }
      ApplicationRecord.with_connection do |connection|
        force_rls!(connection, "timekeeping_kiosk_settings")
        expect_refused_without_company_scope(connection, described_class.new)
        expect(connection.table_exists?(:timekeeping_kiosk_settings)).to be(true)
      end
    end

    # An owner the forced policy applies to sees no rows under another
    # tenant's scope and would drop the setting. With row_security off it fails closed.
    it "turns row security off for its check, so an owner under the policy fails closed instead of seeing no rows" do
      TenantScope.with_company(company.id) { TimekeepingKioskSetting.create!(company: company, identification_mode: "pin_only") }
      ApplicationRecord.with_connection do |connection|
        force_rls!(connection, "timekeeping_kiosk_settings")
        role = "kiosk_settings_owner_#{SecureRandom.hex(4)}"
        connection.execute("CREATE ROLE #{role} NOLOGIN NOSUPERUSER NOBYPASSRLS")
        connection.execute("ALTER TABLE timekeeping_kiosk_settings OWNER TO #{role}")
        guarded = TimekeepingKioskGuards::KIOSK_TABLES + TimekeepingKioskGuards::KIOSK_EVIDENCE_TABLES
        connection.execute("GRANT SELECT, UPDATE ON #{guarded.join(', ')} TO #{role}")
        expect do
          ApplicationRecord.transaction(requires_new: true) do
            connection.execute("SET LOCAL app.current_company_id = '#{company.id + 1_000_000}'")
            connection.execute("SET LOCAL ROLE #{role}")
            expect(connection.select_value("SELECT count(*) FROM timekeeping_kiosk_settings")).to eq(0)
            migrate(described_class.new, :down)
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
        expect(connection.table_exists?(:timekeeping_kiosk_settings)).to be(true)
      end
    end

    it "rolls back an empty table under forced RLS" do
      ApplicationRecord.with_connection do |connection|
        force_rls!(connection, "timekeeping_kiosk_settings")
        migrate(described_class.new, :down)
        expect(connection.table_exists?(:timekeeping_kiosk_settings)).to be(false)
      end
    end
  end

  describe AddPinLookupDigestToKioskCredentials do
    let(:constraint_names) do
      %w[tk_kiosk_creds_lookup_digest_check tk_kiosk_creds_lookup_version_check tk_kiosk_creds_lookup_version_min_check]
    end

    it "removes and restores the columns and their checks on an empty database" do
      ApplicationRecord.with_connection do |connection|
        force_rls!(connection, "timekeeping_kiosk_worker_credentials")
        # The index on these columns is M2b's; dropping a column drops it too.
        migrate(described_class.new, :down)
        expect(connection.column_exists?(:timekeeping_kiosk_worker_credentials, :pin_lookup_digest)).to be(false)
        expect(connection.column_exists?(:timekeeping_kiosk_worker_credentials, :pin_lookup_key_version)).to be(false)
        expect(connection.check_constraints(:timekeeping_kiosk_worker_credentials).map(&:name) & constraint_names).to be_empty

        migrate(described_class.new, :up)
        expect(connection.columns(:timekeeping_kiosk_worker_credentials).to_h { |column| [ column.name, column.sql_type ] })
          .to include("pin_lookup_digest" => "character varying", "pin_lookup_key_version" => "smallint")
        expect(connection.check_constraints(:timekeeping_kiosk_worker_credentials).map(&:name)).to include(*constraint_names)
      end
    end

    it "refuses to roll back while a credential is retained, even with RLS forced and no company scope set" do
      credential_for!(company)
      ApplicationRecord.with_connection do |connection|
        force_rls!(connection, "timekeeping_kiosk_worker_credentials")
        expect_refused_without_company_scope(connection, described_class.new)
        expect(connection.column_exists?(:timekeeping_kiosk_worker_credentials, :pin_lookup_digest)).to be(true)
      end
    end
  end

  describe IndexKioskCredentialsPinLookup do
    self.use_transactional_tests = false

    def with_scratch_schema
      ApplicationRecord.with_connection do |connection|
        original_search_path = connection.schema_search_path
        schema = "kiosk_pin_lookup_#{SecureRandom.hex(6)}"
        connection.execute("CREATE SCHEMA #{schema}")
        connection.schema_search_path = schema
        connection.execute(<<~SQL)
          CREATE TABLE timekeeping_kiosk_worker_credentials (
            id bigint PRIMARY KEY, company_id bigint NOT NULL, status varchar NOT NULL,
            pin_lookup_digest varchar, pin_lookup_key_version smallint
          )
        SQL
        yield connection, schema
      ensure
        connection.schema_search_path = original_search_path
        SpecSchemaCleanup.drop_schema_cascade!(connection, schema)
      end
    end

    def lookup_index(connection)
      connection.indexes(:timekeeping_kiosk_worker_credentials).find { |index| index.name == "idx_tk_kiosk_creds_pin_lookup" }
    end

    it "runs outside a transaction, builds concurrently, repeats safely and rebuilds an interrupted index" do
      expect(described_class.new.disable_ddl_transaction).to be(true)
      with_scratch_schema do |connection, schema|
        original_timeout = connection.select_value("SHOW lock_timeout")
        statements = []
        subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
          statements << payload[:sql] if payload[:sql].include?("idx_tk_kiosk_creds_pin_lookup")
        end
        begin
          described_class.new.up
          described_class.new.up
        ensure
          ActiveSupport::Notifications.unsubscribe(subscriber)
        end
        expect(statements.grep(/CREATE UNIQUE INDEX/).size).to eq(2)
        expect(statements.grep(/CREATE UNIQUE INDEX/)).to all(include("CONCURRENTLY IF NOT EXISTS"))
        connection.execute(<<~SQL)
          UPDATE pg_index SET indisvalid = false WHERE indexrelid = '#{schema}.idx_tk_kiosk_creds_pin_lookup'::regclass
        SQL
        expect(lookup_index(connection).valid?).to be(false)
        described_class.new.up

        expect(lookup_index(connection)).to have_attributes(
          columns: %w[company_id pin_lookup_key_version pin_lookup_digest], unique: true, valid?: true,
          where: "(((status)::text = 'active'::text) AND (pin_lookup_digest IS NOT NULL))"
        )
        expect(connection.select_value("SHOW lock_timeout")).to eq(original_timeout)

        described_class.new.down
        described_class.new.down
        expect(lookup_index(connection)).to be_nil
        expect(connection.select_value("SHOW lock_timeout")).to eq(original_timeout)
      end
    end

    it "checks retained credentials inside its own transaction before dropping the index concurrently" do
      with_scratch_schema do |connection, _schema|
        described_class.new.up
        connection.execute("INSERT INTO timekeeping_kiosk_worker_credentials (id, company_id, status) VALUES (1, 1, 'disabled')")
        expect { described_class.new.down }.to raise_error(ActiveRecord::IrreversibleMigration, /kiosk history must be retained/)
        expect(lookup_index(connection)).to be_present
        expect(connection.transaction_open?).to be(false)

        connection.execute("DELETE FROM timekeeping_kiosk_worker_credentials")
        described_class.new.down
        expect(lookup_index(connection)).to be_nil
      end
    end
  end
end
