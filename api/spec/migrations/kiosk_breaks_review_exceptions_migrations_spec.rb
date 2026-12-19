# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261207120000_add_kiosk_to_timekeeping_breaks")
require Rails.root.join("db/migrate/20261207120100_index_kiosk_breaks_device")
require Rails.root.join("db/migrate/20261207120200_validate_kiosk_break_constraints")
require Rails.root.join("db/migrate/20261207120300_allow_review_exceptions")
require Rails.root.join("db/migrate/20261207120400_index_review_exceptions")
require Rails.root.join("db/migrate/20261207120500_validate_review_exception_constraints")
require Rails.root.join("db/migrate/20261213034339_configure_timekeeping_break_lengths")

# p1.08 B3 migrations (spec 8.0, 8.1 M4, M4b, M4c, M7a, M7b, M7c; 11.3 B3).
RSpec.describe "Kiosk breaks and review exception migrations" do
  let(:break_checks) do
    %w[timekeeping_breaks_phone_link_check timekeeping_breaks_manual_no_kiosk_check timekeeping_breaks_kiosk_check
       timekeeping_breaks_actor_check timekeeping_breaks_end_channel_check timekeeping_breaks_channel_check]
  end
  let(:review_checks) do
    %w[timekeeping_shift_exceptions_review_check timekeeping_shift_exceptions_long_break_check
       timekeeping_shift_exceptions_kiosk_types_check timekeeping_shift_exceptions_review_action_check
       timekeeping_shift_exceptions_kiosk_check timekeeping_shift_exceptions_non_kiosk_ids_check
       timekeeping_shift_exceptions_actor_check]
  end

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

  # Inserts a bare row with foreign keys and triggers off, so a migration's
  # guard can be tested on an otherwise empty database.
  def insert_unchecked!(connection, table, columns)
    connection.execute("SET LOCAL session_replication_role = replica")
    names = columns.keys.join(", ")
    values = columns.values.map { |value| connection.quote(value.is_a?(Hash) ? value.to_json : value) }.join(", ")
    connection.execute("INSERT INTO #{table} (#{names}) VALUES (#{values})")
  ensure
    connection.execute("SET LOCAL session_replication_role = origin")
  end

  def base_break(overrides = {})
    {
      company_id: 1, clock_subject_id: 1, employee_id: 1, shift_id: 1, module_switch_id: 1, break_type: "paid_rest",
      capture_channel: "kiosk", status: "active", started_at: "2026-12-08 00:00:00", start_work_date: "2026-12-08",
      workweek_started_on: "2026-12-06", timezone: "Pacific/Guam", start_action_key: "spec-break", kiosk_device_id: 1,
      kiosk_session_id: 1, created_at: "2026-12-08 00:00:00", updated_at: "2026-12-08 00:00:00"
    }.merge(overrides)
  end

  def base_exception(overrides = {})
    {
      company_id: 1, clock_subject_id: 1, employee_id: 1, shift_id: 1, module_switch_id: 1, actor_user_id: 1,
      employee_account_link_id: 1, exception_type: "long_break_review", authority_kind: "worker_report",
      capture_channel: "phone", recorded_at: "2026-12-08 00:00:00", work_date: "2026-12-08",
      workweek_started_on: "2026-12-06", timezone: "Pacific/Guam", reason: "Review", evidence_summary: "Evidence",
      client_action_key: "spec-review", metadata: { "break_id" => "1" }, created_at: "2026-12-08 00:00:00"
    }.merge(overrides)
  end

  def expect_refused_without_company_scope(connection, migration, message)
    expect do
      ApplicationRecord.transaction(requires_new: true) do
        connection.execute("RESET app.current_company_id")
        migrate(migration, :down)
      end
    end.to raise_error(ActiveRecord::IrreversibleMigration, message)
  end

  after do
    TimekeepingBreak.reset_column_information
    TimekeepingShiftException.reset_column_information
  end

  describe AddKioskToTimekeepingBreaks do
    it "runs down and up on an empty database, restoring the checks and the break guard" do
      ApplicationRecord.with_connection do |connection|
        migrate(ConfigureTimekeepingBreakLengths.new, :down)
        force_rls!(connection, "timekeeping_breaks")
        migrate(described_class.new, :down)
        expect(connection.column_exists?(:timekeeping_breaks, :kiosk_device_id)).to be(false)
        expect(connection.column_exists?(:timekeeping_breaks, :end_capture_channel)).to be(false)
        expect(connection.columns(:timekeeping_breaks).find { |column| column.name == "actor_user_id" }.null).to be(false)
        expect(check_definition(connection, :timekeeping_breaks, "timekeeping_breaks_channel_check")).not_to include("kiosk")
        expect(connection.select_value("SELECT prosrc FROM pg_proc WHERE proname = 'protect_timekeeping_break_lifecycle'"))
          .not_to include("kiosk_device_id")

        migrate(described_class.new, :up)
        migrate(ConfigureTimekeepingBreakLengths.new, :up)
        expect(connection.check_constraints(:timekeeping_breaks).map(&:name)).to include(*break_checks)
        expect(connection.foreign_key_exists?(:timekeeping_breaks, name: :fk_timekeeping_breaks_kiosk_session)).to be(true)
        expect(DatabaseIntegrity.verify!(connection)).to be(true)
      end
    end

    it "refuses to roll back while a kiosk break is retained, with RLS forced and no company scope set" do
      ApplicationRecord.with_connection do |connection|
        insert_unchecked!(connection, :timekeeping_breaks, base_break)
        force_rls!(connection, "timekeeping_breaks")
        expect_refused_without_company_scope(connection, described_class.new, /kiosk history must be retained/)
        expect(connection.column_exists?(:timekeeping_breaks, :kiosk_device_id)).to be(true)
      end
    end

    it "turns row security off for its checks, so an owner under the policy fails closed" do
      ApplicationRecord.with_connection do |connection|
        insert_unchecked!(connection, :timekeeping_breaks, base_break)
        force_rls!(connection, "timekeeping_breaks")
        role = "kiosk_breaks_owner_#{SecureRandom.hex(4)}"
        connection.execute("CREATE ROLE #{role} NOLOGIN NOSUPERUSER NOBYPASSRLS")
        connection.execute("ALTER TABLE timekeeping_breaks OWNER TO #{role}")
        guarded = TimekeepingKioskGuards::KIOSK_TABLES + TimekeepingKioskGuards::KIOSK_EVIDENCE_TABLES
        connection.execute("GRANT SELECT, UPDATE ON #{guarded.join(', ')} TO #{role}")
        expect do
          ApplicationRecord.transaction(requires_new: true) do
            connection.execute("SET LOCAL app.current_company_id = '999999999'")
            connection.execute("SET LOCAL ROLE #{role}")
            expect(connection.select_value("SELECT count(*) FROM timekeeping_breaks")).to eq(0)
            migrate(described_class.new, :down)
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
        expect(connection.column_exists?(:timekeeping_breaks, :kiosk_device_id)).to be(true)
      end
    end
  end

  describe ValidateKioskBreakConstraints do
    it "validates the NOT VALID checks and has a no-op down" do
      ApplicationRecord.with_connection do |connection|
        expect { migrate(described_class.new, :down) }.not_to raise_error
        expect(connection.check_constraints(:timekeeping_breaks).map(&:name)).to include(*break_checks)
        migrate(described_class.new, :up)
        not_valid = connection.select_values(<<~SQL)
          SELECT conname FROM pg_constraint WHERE conrelid = 'timekeeping_breaks'::regclass AND NOT convalidated
        SQL
        expect(not_valid).to be_empty
      end
    end
  end

  describe AllowReviewExceptions do
    it "runs down and up on an empty database, restoring the three replaced checks exactly" do
      ApplicationRecord.with_connection do |connection|
        force_rls!(connection, "timekeeping_shift_exceptions")
        migrate(described_class.new, :down)
        expect(connection.column_exists?(:timekeeping_shift_exceptions, :kiosk_session_id)).to be(false)
        expect(connection.check_constraints(:timekeeping_shift_exceptions).map(&:name) & review_checks).to be_empty
        expect(check_definition(connection, :timekeeping_shift_exceptions, "timekeeping_shift_exceptions_type_check"))
          .not_to include("long_break_review")
        expect(check_definition(connection, :timekeeping_shift_exceptions, "timekeeping_shift_exceptions_channel_check"))
          .not_to include("kiosk")

        migrate(described_class.new, :up)
        expect(connection.check_constraints(:timekeeping_shift_exceptions).map(&:name)).to include(*review_checks)
        expect(connection.foreign_key_exists?(:timekeeping_shift_exceptions,
          name: :fk_timekeeping_shift_exceptions_kiosk_session)).to be(true)
      end
    end

    it "refuses to roll back while a phone long-break review is retained, with RLS forced and no company scope" do
      ApplicationRecord.with_connection do |connection|
        insert_unchecked!(connection, :timekeeping_shift_exceptions, base_exception)
        force_rls!(connection, "timekeeping_shift_exceptions")
        expect_refused_without_company_scope(connection, described_class.new, /Review exceptions.*must be retained/)
        expect(connection.column_exists?(:timekeeping_shift_exceptions, :kiosk_device_id)).to be(true)
      end
    end

    it "refuses to roll back while a kiosk review is retained" do
      ApplicationRecord.with_connection do |connection|
        insert_unchecked!(connection, :timekeeping_shift_exceptions, base_exception(capture_channel: "kiosk",
          actor_user_id: nil, employee_account_link_id: nil, kiosk_device_id: 1, kiosk_session_id: 1))
        force_rls!(connection, "timekeeping_shift_exceptions")
        expect_refused_without_company_scope(connection, described_class.new, /kiosk history must be retained/)
      end
    end

    # An owner the forced policy applies to would see no rows and drop the
    # columns. With row_security off it fails closed instead.
    it "turns row security off for its checks, so an owner under the policy fails closed" do
      ApplicationRecord.with_connection do |connection|
        insert_unchecked!(connection, :timekeeping_shift_exceptions, base_exception)
        force_rls!(connection, "timekeeping_shift_exceptions")
        role = "review_exceptions_owner_#{SecureRandom.hex(4)}"
        connection.execute("CREATE ROLE #{role} NOLOGIN NOSUPERUSER NOBYPASSRLS")
        connection.execute("ALTER TABLE timekeeping_shift_exceptions OWNER TO #{role}")
        guarded = TimekeepingKioskGuards::KIOSK_TABLES + TimekeepingKioskGuards::KIOSK_EVIDENCE_TABLES
        connection.execute("GRANT SELECT, UPDATE ON #{guarded.join(', ')} TO #{role}")
        expect do
          ApplicationRecord.transaction(requires_new: true) do
            connection.execute("SET LOCAL app.current_company_id = '999999999'")
            connection.execute("SET LOCAL ROLE #{role}")
            expect(connection.select_value("SELECT count(*) FROM timekeeping_shift_exceptions")).to eq(0)
            migrate(described_class.new, :down)
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
        expect(connection.column_exists?(:timekeeping_shift_exceptions, :kiosk_device_id)).to be(true)
      end
    end
  end

  describe ValidateReviewExceptionConstraints do
    it "validates the checks and keys and has a no-op down" do
      ApplicationRecord.with_connection do |connection|
        expect { migrate(described_class.new, :down) }.not_to raise_error
        expect(connection.check_constraints(:timekeeping_shift_exceptions).map(&:name)).to include(*review_checks)
        migrate(described_class.new, :up)
        not_valid = connection.select_values(<<~SQL)
          SELECT conname FROM pg_constraint WHERE conrelid = 'timekeeping_shift_exceptions'::regclass AND NOT convalidated
        SQL
        expect(not_valid).to be_empty
      end
    end
  end

  context "concurrent index migrations" do
    self.use_transactional_tests = false

    def with_scratch_schema(table_sql)
      ApplicationRecord.with_connection do |connection|
        original_search_path = connection.schema_search_path
        schema = "kiosk_b3_#{SecureRandom.hex(6)}"
        connection.execute("CREATE SCHEMA #{schema}")
        connection.schema_search_path = schema
        connection.execute(table_sql)
        yield connection, schema
      ensure
        connection.schema_search_path = original_search_path
        SpecSchemaCleanup.drop_schema_cascade!(connection, schema)
      end
    end

    def index_names(connection, table)
      connection.indexes(table).map(&:name)
    end

    def capture_index_sql(pattern)
      statements = []
      subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
        statements << payload[:sql] if payload[:sql].match?(pattern)
      end
      yield
      statements
    ensure
      ActiveSupport::Notifications.unsubscribe(subscriber)
    end

    describe IndexKioskBreaksDevice do
      it "builds concurrently outside a transaction, repeats safely and rebuilds an interrupted index" do
        expect(described_class.new.disable_ddl_transaction).to be(true)
        with_scratch_schema("CREATE TABLE timekeeping_breaks (id bigint PRIMARY KEY, company_id bigint, kiosk_device_id bigint)") do |connection, schema|
          statements = capture_index_sql(/idx_timekeeping_breaks_kiosk_device/) do
            described_class.new.up
            described_class.new.up
          end
          expect(statements.grep(/CREATE INDEX/)).to all(include("CONCURRENTLY IF NOT EXISTS"))
          connection.execute("UPDATE pg_index SET indisvalid = false WHERE indexrelid = '#{schema}.idx_timekeeping_breaks_kiosk_device'::regclass")
          described_class.new.up
          index = connection.indexes(:timekeeping_breaks).find { |row| row.name == "idx_timekeeping_breaks_kiosk_device" }
          expect(index).to have_attributes(columns: %w[company_id kiosk_device_id], valid?: true, where: "(kiosk_device_id IS NOT NULL)")
          described_class.new.down
          described_class.new.down
          expect(index_names(connection, :timekeeping_breaks)).not_to include("idx_timekeeping_breaks_kiosk_device")
        end
      end
    end

    describe IndexReviewExceptions do
      let(:table_sql) do
        <<~SQL
          CREATE TABLE timekeeping_shift_exceptions (
            id bigint PRIMARY KEY, company_id bigint NOT NULL, shift_id bigint NOT NULL, related_shift_id bigint,
            exception_type varchar NOT NULL, work_date date NOT NULL, authority_kind varchar NOT NULL,
            capture_channel varchar NOT NULL, kiosk_device_id bigint, metadata jsonb NOT NULL DEFAULT '{}'
          );
          CREATE UNIQUE INDEX idx_timekeeping_shift_exceptions_meal_waiver_unique ON timekeeping_shift_exceptions
            (company_id, shift_id, exception_type, work_date, authority_kind) WHERE related_shift_id IS NULL;
        SQL
      end
      let(:new_indexes) { described_class::NEW_INDEXES.keys.map(&:to_s) }

      it "swaps the meal-waiver index, adds the review indexes concurrently and can run twice" do
        expect(described_class.new.disable_ddl_transaction).to be(true)
        with_scratch_schema(table_sql) do |connection, _schema|
          original_timeout = connection.select_value("SHOW lock_timeout")
          statements = capture_index_sql(/CREATE (UNIQUE )?INDEX/) do
            described_class.new.up
            described_class.new.up
          end
          expect(statements).to all(include("CONCURRENTLY IF NOT EXISTS"))
          expect(index_names(connection, :timekeeping_shift_exceptions)).to include(*new_indexes)
          expect(index_names(connection, :timekeeping_shift_exceptions)).not_to include("idx_timekeeping_shift_exceptions_meal_waiver_unique")
          expect(connection.select_value("SHOW lock_timeout")).to eq(original_timeout)

          # Two breaks on one stale shift give two rows; the same break action twice is refused.
          insert = lambda do |id, metadata|
            connection.execute(<<~SQL)
              INSERT INTO timekeeping_shift_exceptions (id, company_id, shift_id, exception_type, work_date, authority_kind,
                capture_channel, metadata)
              VALUES (#{id}, 1, 1, 'stale_shift_review', '2026-12-08', 'worker_report', 'kiosk', '#{metadata.to_json}')
            SQL
          end
          insert.call(1, { action_kind: "break_start", break_id: "1" })
          insert.call(2, { action_kind: "break_start", break_id: "2" })
          expect { insert.call(3, { action_kind: "break_start", break_id: "1" }) }
            .to raise_error(ActiveRecord::RecordNotUnique, /stale_review_unique/)
          connection.execute("DELETE FROM timekeeping_shift_exceptions")
        end
      end

      it "checks retained reviews in its own transaction, then restores the old index without PG::ActiveSqlTransaction" do
        with_scratch_schema(table_sql) do |connection, _schema|
          described_class.new.up
          connection.execute(<<~SQL)
            INSERT INTO timekeeping_shift_exceptions (id, company_id, shift_id, exception_type, work_date, authority_kind,
              capture_channel, metadata)
            VALUES (1, 1, 1, 'long_break_review', '2026-12-08', 'worker_report', 'phone', '{"break_id":"1"}')
          SQL
          force_rls!(connection, "timekeeping_shift_exceptions")
          connection.execute("RESET app.current_company_id")
          expect { described_class.new.down }.to raise_error(ActiveRecord::IrreversibleMigration, /must be retained/)
          expect(connection.transaction_open?).to be(false)
          expect(index_names(connection, :timekeeping_shift_exceptions)).to include(*new_indexes)

          connection.execute("DELETE FROM timekeeping_shift_exceptions")
          expect { described_class.new.down }.not_to raise_error
          described_class.new.down
          expect(index_names(connection, :timekeeping_shift_exceptions)).to include("idx_timekeeping_shift_exceptions_meal_waiver_unique")
          expect(index_names(connection, :timekeeping_shift_exceptions) & new_indexes).to be_empty
        end
      end

      it "turns row security off in down, so a non-superuser owner under forced RLS fails closed" do
        with_scratch_schema(table_sql) do |connection, schema|
          described_class.new.up
          connection.execute(<<~SQL)
            INSERT INTO timekeeping_shift_exceptions (id, company_id, shift_id, exception_type, work_date, authority_kind,
              capture_channel, metadata)
            VALUES (1, 1, 1, 'long_break_review', '2026-12-08', 'worker_report', 'phone', '{"break_id":"1"}')
          SQL
          connection.execute("ALTER TABLE timekeeping_shift_exceptions ENABLE ROW LEVEL SECURITY")
          connection.execute("ALTER TABLE timekeeping_shift_exceptions FORCE ROW LEVEL SECURITY")
          connection.execute(<<~SQL)
            CREATE POLICY scratch_company_isolation ON timekeeping_shift_exceptions
            USING (company_id = NULLIF(current_setting('app.current_company_id', true), '')::bigint)
          SQL
          role = "m7b_owner_#{SecureRandom.hex(4)}"
          connection.execute("CREATE ROLE #{role} NOLOGIN NOSUPERUSER NOBYPASSRLS")
          begin
            connection.execute("GRANT USAGE, CREATE ON SCHEMA #{schema} TO #{role}")
            connection.execute("ALTER TABLE timekeeping_shift_exceptions OWNER TO #{role}")
            connection.execute("SET app.current_company_id = '999999999'")
            connection.execute("SET ROLE #{role}")
            expect(connection.select_value("SELECT count(*) FROM timekeeping_shift_exceptions")).to eq(0)
            expect { described_class.new.down }.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
            expect(connection.transaction_open?).to be(false)
            expect(index_names(connection, :timekeeping_shift_exceptions)).to include(*new_indexes)
          ensure
            connection.execute("RESET ROLE")
            connection.execute("RESET app.current_company_id")
            connection.execute("ALTER TABLE timekeeping_shift_exceptions OWNER TO CURRENT_USER")
            connection.execute("REVOKE ALL ON SCHEMA #{schema} FROM #{role}")
            connection.execute("DROP ROLE #{role}")
          end
        end
      end
    end
  end
end
