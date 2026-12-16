# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261207140000_create_timekeeping_kiosk_action_intents")
require Rails.root.join("db/migrate/20261207140100_index_kiosk_intent_references")
require Rails.root.join("db/migrate/20261207140200_link_kiosk_intents_to_clock_actions")
require Rails.root.join("db/migrate/20261207140300_create_timekeeping_kiosk_leaving_reports")

# p1.08 B4b migrations (spec 8.0, 8.1 M8, M8a, M8b, M10; 11.3 B4b "schema on
# a real database").
RSpec.describe "Kiosk delivery migrations" do
  let(:delivery_tables) { %w[timekeeping_kiosk_action_intents timekeeping_kiosk_action_intent_reviews timekeeping_kiosk_leaving_reports] }

  def migrate(migration, direction)
    migration.suppress_messages { migration.public_send(direction) }
  end

  def force_rls!(connection, *tables)
    tables.each do |table|
      connection.execute("ALTER TABLE #{table} ENABLE ROW LEVEL SECURITY")
      connection.execute("ALTER TABLE #{table} FORCE ROW LEVEL SECURITY")
    end
  end

  def session_function(connection)
    connection.select_value("SELECT prosrc FROM pg_proc WHERE proname = 'protect_timekeeping_kiosk_session_lifecycle'")
  end

  # A bare row with foreign keys and triggers off, so a guard can be tested
  # on an otherwise empty database. Check constraints still apply. The
  # savepoint undoes the role change if the insert fails.
  def insert_unchecked!(connection, table, columns)
    names = columns.keys.join(", ")
    values = columns.values.map { |value| connection.quote(value) }.join(", ")
    without_triggers(connection) { connection.select_value("INSERT INTO #{table} (#{names}) VALUES (#{values}) RETURNING id") }
  end

  def without_triggers(connection)
    ApplicationRecord.transaction(requires_new: true) do
      connection.execute("SET LOCAL session_replication_role = replica")
      result = yield
      connection.execute("SET LOCAL session_replication_role = origin")
      result
    end
  end

  def insert_intent!(connection, overrides = {})
    insert_unchecked!(connection, :timekeeping_kiosk_action_intents, {
      company_id: 1, kiosk_device_id: 1, kiosk_session_id: 1, clock_subject_id: 1, employee_id: 1, action_key: "k-1",
      action_kind: "clock_in", created_by: "notice", elapsed_ms: 0, received_at: "2026-12-08 00:00:00",
      commit_due_at: "2026-12-08 00:00:05", timing_trusted: true, grant_expires_at: "2026-12-08 00:20:00",
      created_at: "2026-12-08 00:00:00"
    }.merge(overrides))
  end

  def expect_refused_without_company_scope(connection, migration)
    expect do
      ApplicationRecord.transaction(requires_new: true) do
        connection.execute("RESET app.current_company_id")
        migrate(migration, :down)
      end
    end.to raise_error(ActiveRecord::IrreversibleMigration, /kiosk history must be retained/)
  end

  # Newest first, the order a rollback runs them. M8a's concurrent index
  # changes run plainly inside the spec's transaction; the scratch-schema
  # spec below proves the concurrent build.
  def delivery_migrations
    [
      CreateTimekeepingKioskLeavingReports.new, LinkKioskIntentsToClockActions.new,
      KioskPlainIndexMigration.wrap(IndexKioskIntentReferences.new), CreateTimekeepingKioskActionIntents.new
    ]
  end

  after { TimekeepingKioskSession.reset_column_information }

  it "runs M10, M8b, M8a and M8 down and back up on an empty database" do
    ApplicationRecord.with_connection do |connection|
      force_rls!(connection, "timekeeping_kiosk_sessions", *delivery_tables)
      delivery_migrations.each { |migration| migrate(migration, :down) }
      delivery_tables.each { |table| expect(connection.table_exists?(table)).to be(false) }
      expect(connection.column_exists?(:timekeeping_kiosk_sessions, :commit_grant_digest)).to be(false)
      expect(connection.index_name_exists?(:timekeeping_clock_actions, "idx_timekeeping_clock_actions_tenant_key")).to be(false)
      expect(session_function(connection)).not_to include("commit_grant")
      expect(session_function(connection)).to include("can only move forward")
      functions = connection.select_values(<<~SQL)
        SELECT proname FROM pg_proc WHERE proname IN ('protect_timekeeping_kiosk_action_intent',
          'protect_timekeeping_kiosk_action_intent_reviews', 'protect_timekeeping_kiosk_leaving_reports')
      SQL
      expect(functions).to be_empty

      delivery_migrations.reverse_each { |migration| migrate(migration, :up) }
      delivery_tables.each { |table| expect(connection.table_exists?(table)).to be(true) }
      expect(connection.foreign_key_exists?(:timekeeping_kiosk_action_intents, name: :fk_tk_kiosk_intents_clock_action)).to be(true)
      expect(connection.select_value(<<~SQL)).to be(true)
        SELECT convalidated FROM pg_constraint WHERE conname = 'tk_kiosk_sessions_commit_grant_check'
      SQL
      expect(session_function(connection)).to include("commit grant revocation is written once")
      expect(DatabaseIntegrity.verify!(connection)).to be(true)
      policies = connection.select_rows(<<~SQL).to_h
        SELECT tablename, count(*) FROM pg_policies WHERE tablename IN (#{delivery_tables.map { |table| connection.quote(table) }.join(', ')})
        GROUP BY tablename
      SQL
      expect(policies.keys).to match_array(delivery_tables)
    end
  end

  it "refuses M8's and M10's rollback while an intent is retained, with RLS forced and no company scope set" do
    ApplicationRecord.with_connection do |connection|
      insert_intent!(connection)
      force_rls!(connection, *delivery_tables)
      expect_refused_without_company_scope(connection, CreateTimekeepingKioskLeavingReports.new)
      migrate(LinkKioskIntentsToClockActions.new, :down)
      migrate(KioskPlainIndexMigration.wrap(IndexKioskIntentReferences.new), :down)
      expect_refused_without_company_scope(connection, CreateTimekeepingKioskActionIntents.new)
      expect(connection.table_exists?(:timekeeping_kiosk_action_intents)).to be(true)
      expect(connection.column_exists?(:timekeeping_kiosk_sessions, :commit_grant_digest)).to be(true)
    end
  end

  # An owner the forced policy applies to would see no rows and drop the
  # tables. With row_security off it fails closed instead.
  it "turns row security off for its check, so an owner under the policy fails closed" do
    ApplicationRecord.with_connection do |connection|
      insert_intent!(connection)
      force_rls!(connection, *delivery_tables)
      role = "kiosk_delivery_owner_#{SecureRandom.hex(4)}"
      connection.execute("CREATE ROLE #{role} NOLOGIN NOSUPERUSER NOBYPASSRLS")
      connection.execute("ALTER TABLE timekeeping_kiosk_action_intents OWNER TO #{role}")
      guarded = TimekeepingKioskGuards::KIOSK_TABLES + TimekeepingKioskGuards::KIOSK_EVIDENCE_TABLES
      connection.execute("GRANT SELECT, UPDATE ON #{guarded.join(', ')} TO #{role}")
      expect do
        ApplicationRecord.transaction(requires_new: true) do
          connection.execute("SET LOCAL app.current_company_id = '999999999'")
          connection.execute("SET LOCAL ROLE #{role}")
          expect(connection.select_value("SELECT count(*) FROM timekeeping_kiosk_action_intents")).to eq(0)
          migrate(CreateTimekeepingKioskLeavingReports.new, :down)
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
      expect(connection.table_exists?(:timekeeping_kiosk_leaving_reports)).to be(true)
    end
  end

  it "fails M8's own rollback closed for an owner that is neither a superuser nor able to bypass RLS" do
    ApplicationRecord.with_connection do |connection|
      force_rls!(connection, *delivery_tables)
      migrate(CreateTimekeepingKioskLeavingReports.new, :down)
      migrate(LinkKioskIntentsToClockActions.new, :down)
      migrate(KioskPlainIndexMigration.wrap(IndexKioskIntentReferences.new), :down)
      role = "kiosk_m8_owner_#{SecureRandom.hex(4)}"
      connection.execute("CREATE ROLE #{role} NOLOGIN NOSUPERUSER NOBYPASSRLS")
      expect(connection.select_rows("SELECT rolsuper, rolbypassrls FROM pg_roles WHERE rolname = #{connection.quote(role)}"))
        .to eq([ [ false, false ] ])
      connection.execute("ALTER TABLE timekeeping_kiosk_action_intents OWNER TO #{role}")
      guarded = (TimekeepingKioskGuards::KIOSK_TABLES + TimekeepingKioskGuards::KIOSK_EVIDENCE_TABLES)
        .select { |table| connection.table_exists?(table) }
      connection.execute("GRANT SELECT, UPDATE ON #{guarded.join(', ')} TO #{role}")
      expect do
        ApplicationRecord.transaction(requires_new: true) do
          connection.execute("SET LOCAL app.current_company_id = '999999999'")
          connection.execute("SET LOCAL ROLE #{role}")
          expect(connection.select_value("SELECT count(*) FROM timekeeping_kiosk_action_intents")).to eq(0)
          migrate(CreateTimekeepingKioskActionIntents.new, :down)
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
      expect(connection.table_exists?(:timekeeping_kiosk_action_intents)).to be(true)
    end
  end

  it "refuses an intent outcome that doesn't fit, and a committed or refused row without outcome_attended" do
    ApplicationRecord.with_connection do |connection|
      checks = {
        { outcome: "dropped", outcome_reason: "canceled", outcome_at: "2026-12-08 00:01:00" } => "tk_kiosk_intents_outcome_reason_check",
        { outcome: "refused", outcome_reason: "Bad Code", outcome_attended: true, outcome_at: "2026-12-08 00:01:00" } =>
          "tk_kiosk_intents_outcome_reason_check",
        { outcome: "refused", outcome_reason: "already_clocked_in", outcome_at: "2026-12-08 00:01:00" } =>
          "tk_kiosk_intents_outcome_attended_check",
        { outcome: "committed", clock_action_id: 1, outcome_at: "2026-12-08 00:01:00" } => "tk_kiosk_intents_outcome_attended_check",
        { clock_action_id: 1 } => "tk_kiosk_intents_committed_check",
        { outcome: "unresolved", outcome_reason: "sweep" } => "tk_kiosk_intents_outcome_at_check",
        { timing_trusted: true, elapsed_ms: 12_000 } => "tk_kiosk_intents_trusted_check",
        { created_by: "commit" } => "tk_kiosk_intents_elapsed_check",
        { commit_due_at: "2026-12-08 00:00:06" } => "tk_kiosk_intents_due_check"
      }
      checks.each do |overrides, name|
        expect do
          ApplicationRecord.transaction(requires_new: true) { insert_intent!(connection, overrides.merge(action_key: "k-#{name}")) }
        end.to raise_error(ActiveRecord::StatementInvalid, /#{name}/), name
      end
    end
  end

  it "keeps the intent's identity, writes its outcome once and refuses DELETE and TRUNCATE" do
    ApplicationRecord.with_connection do |connection|
      id = insert_intent!(connection)
      run = lambda do |sql|
        ApplicationRecord.transaction(requires_new: true) { connection.execute(sql) }
      end
      expect { run.call("UPDATE timekeeping_kiosk_action_intents SET action_key = 'other' WHERE id = #{id}") }
        .to raise_error(ActiveRecord::StatementInvalid, /identity is immutable/)
      expect { run.call("UPDATE timekeeping_kiosk_action_intents SET outcome_attended = true WHERE id = #{id}") }
        .to raise_error(ActiveRecord::StatementInvalid, /must write an outcome/)
      # The row has no parents, so the allowed update runs with the keys off;
      # the refusals above and below are raised by the trigger before any key check.
      without_triggers(connection) do
        connection.execute("UPDATE timekeeping_kiosk_action_intents SET outcome = 'canceled', outcome_reason = 'canceled', " \
          "outcome_at = '2026-12-08 00:00:03' WHERE id = #{id}")
      end
      expect { run.call("UPDATE timekeeping_kiosk_action_intents SET outcome = 'dropped', outcome_reason = 'slept' WHERE id = #{id}") }
        .to raise_error(ActiveRecord::StatementInvalid, /written once/)
      expect { run.call("DELETE FROM timekeeping_kiosk_action_intents WHERE id = #{id}") }
        .to raise_error(ActiveRecord::StatementInvalid, /retained and cannot be deleted/)
      expect { run.call("TRUNCATE timekeeping_kiosk_action_intents CASCADE") }
        .to raise_error(ActiveRecord::StatementInvalid, /retained and cannot be deleted/)
    end
  end

  it "keeps reviews and leaving reports append-only" do
    ApplicationRecord.with_connection do |connection|
      review_id = insert_unchecked!(connection, :timekeeping_kiosk_action_intent_reviews,
        company_id: 1, intent_id: 1, actor_user_id: 1, note: "Fixed", created_at: "2026-12-08 00:00:00")
      report_id = insert_unchecked!(connection, :timekeeping_kiosk_leaving_reports,
        company_id: 1, kiosk_device_id: 1, kiosk_session_id: 1, clock_subject_id: 1, employee_id: 1, intent_id: 1,
        action_key: "leave", reported_at: "2026-12-08 08:00:00", created_at: "2026-12-08 08:00:00")
      {
        "timekeeping_kiosk_action_intent_reviews" => [ review_id, "note = 'Changed'" ],
        "timekeeping_kiosk_leaving_reports" => [ report_id, "reported_at = '2026-12-08 09:00:00'" ]
      }.each do |table, (id, change)|
        expect do
          ApplicationRecord.transaction(requires_new: true) { connection.execute("UPDATE #{table} SET #{change} WHERE id = #{id}") }
        end.to raise_error(ActiveRecord::StatementInvalid, /append-only/)
        expect do
          ApplicationRecord.transaction(requires_new: true) { connection.execute("DELETE FROM #{table} WHERE id = #{id}") }
        end.to raise_error(ActiveRecord::StatementInvalid, /append-only/)
      end
      expect do
        ApplicationRecord.transaction(requires_new: true) do
          insert_unchecked!(connection, :timekeeping_kiosk_action_intent_reviews,
            company_id: 1, intent_id: 2, actor_user_id: 1, note: "x" * 501, created_at: "2026-12-08 00:00:00")
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /tk_kiosk_intent_reviews_note_check/)
      expect do
        ApplicationRecord.transaction(requires_new: true) do
          insert_unchecked!(connection, :timekeeping_kiosk_action_intent_reviews,
            company_id: 1, intent_id: 1, actor_user_id: 2, created_at: "2026-12-08 00:00:00")
        end
      end.to raise_error(ActiveRecord::RecordNotUnique, /idx_tk_kiosk_intent_reviews_intent/)
    end
  end

  it "refuses a duplicate grant digest and grant columns that don't fit the session" do
    ApplicationRecord.with_connection do |connection|
      session = lambda do |overrides|
        insert_unchecked!(connection, :timekeeping_kiosk_sessions, {
          company_id: 1, kiosk_device_id: 1, site_id: 1, clock_subject_id: 1, employee_id: 1, module_switch_id: 1,
          session_token_digest: SecureRandom.hex(32), status: "active", started_at: "2026-12-08 00:00:00",
          expires_at: "2026-12-08 00:02:00", created_at: "2026-12-08 00:00:00", updated_at: "2026-12-08 00:00:00"
        }.merge(overrides))
      end
      digest = "c" * 64
      session.call(commit_grant_digest: digest, commit_grant_expires_at: "2026-12-08 00:20:00")
      expect do
        ApplicationRecord.transaction(requires_new: true) do
          session.call(commit_grant_digest: digest, commit_grant_expires_at: "2026-12-08 00:20:00")
        end
      end.to raise_error(ActiveRecord::RecordNotUnique, /idx_tk_kiosk_sessions_commit_grant_digest/)
      [
        { commit_grant_digest: "d" * 64, commit_grant_expires_at: "2026-12-08 00:20:01" },
        { commit_grant_digest: "e" * 64 },
        { commit_grant_digest: "f" * 64, commit_grant_expires_at: "2026-12-08 00:20:00", commit_grant_revoked_at: "2026-12-08 00:05:00" },
        { commit_grant_digest: "a" * 64, commit_grant_expires_at: "2026-12-08 00:20:00", commit_grant_revoked_at: "2026-12-08 00:05:00",
          commit_grant_revoked_reason: "terminated" }
      ].each do |overrides|
        expect do
          ApplicationRecord.transaction(requires_new: true) { session.call(overrides) }
        end.to raise_error(ActiveRecord::StatementInvalid, /tk_kiosk_sessions_commit_grant_check/), overrides.inspect
      end
    end
  end

  context "M8a's concurrent indexes" do
    self.use_transactional_tests = false

    def with_scratch_schema(table_sql)
      ApplicationRecord.with_connection do |connection|
        original_search_path = connection.schema_search_path
        schema = "kiosk_b4b_#{SecureRandom.hex(6)}"
        connection.execute("CREATE SCHEMA #{schema}")
        connection.schema_search_path = schema
        connection.execute(table_sql)
        yield connection, schema
      ensure
        connection.schema_search_path = original_search_path
        SpecSchemaCleanup.drop_schema_cascade!(connection, schema)
      end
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

    it "builds both indexes concurrently outside a transaction, can run twice and rebuilds an interrupted index" do
      expect(IndexKioskIntentReferences.new.disable_ddl_transaction).to be(true)
      table_sql = <<~SQL
        CREATE TABLE timekeeping_clock_actions (id bigint PRIMARY KEY, company_id bigint NOT NULL);
        CREATE TABLE timekeeping_kiosk_sessions (id bigint PRIMARY KEY, company_id bigint NOT NULL, commit_grant_digest varchar);
      SQL
      with_scratch_schema(table_sql) do |connection, schema|
        original_timeout = connection.select_value("SHOW lock_timeout")
        statements = capture_index_sql(/CREATE UNIQUE INDEX/) do
          IndexKioskIntentReferences.new.up
          IndexKioskIntentReferences.new.up
        end
        expect(statements.size).to eq(4)
        expect(statements).to all(include("CONCURRENTLY IF NOT EXISTS"))
        expect(connection.select_value("SHOW lock_timeout")).to eq(original_timeout)

        connection.execute("UPDATE pg_index SET indisvalid = false WHERE indexrelid = '#{schema}.idx_tk_kiosk_sessions_commit_grant_digest'::regclass")
        IndexKioskIntentReferences.new.up
        grant_index = connection.indexes(:timekeeping_kiosk_sessions).find { |row| row.name == "idx_tk_kiosk_sessions_commit_grant_digest" }
        expect(grant_index).to have_attributes(unique: true, valid?: true, where: "(commit_grant_digest IS NOT NULL)")
        action_index = connection.indexes(:timekeeping_clock_actions).find { |row| row.name == "idx_timekeeping_clock_actions_tenant_key" }
        expect(action_index).to have_attributes(columns: %w[id company_id], unique: true)

        IndexKioskIntentReferences.new.down
        IndexKioskIntentReferences.new.down
        expect(connection.indexes(:timekeeping_kiosk_sessions)).to be_empty
        expect(connection.indexes(:timekeeping_clock_actions)).to be_empty
      end
    end
  end
end
