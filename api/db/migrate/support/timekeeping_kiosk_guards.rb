# frozen_string_literal: true

module TimekeepingKioskGuards
  # Delivery tables (p1.08 B4b) reference sessions and each other, so they
  # come first, in the order a running delivery write locks them.
  KIOSK_TABLES = %w[
    timekeeping_kiosk_leaving_reports timekeeping_kiosk_action_intent_reviews timekeeping_kiosk_action_intents
    timekeeping_kiosk_devices timekeeping_kiosk_worker_credentials timekeeping_kiosk_sessions timekeeping_kiosk_lock_events
    timekeeping_kiosk_settings
  ].freeze
  # Referencing tables first, matching the FK order of a running kiosk write.
  # Breaks (M4) and review exceptions (M7a) carry kiosk ids from p1.08 B3.
  KIOSK_EVIDENCE_TABLES = %w[
    timekeeping_shift_exceptions timekeeping_breaks timekeeping_work_choice_records timekeeping_clock_actions
    timekeeping_punches
  ].freeze

  # Runs before any destructive step of a kiosk rollback, so a database with
  # retained kiosk state keeps its full schema and only application code rolls
  # back. Expects the caller's lock_timeout and row_security settings. Each
  # kiosk migration rolls back in turn, so a table or column an earlier
  # rollback already removed is skipped instead of raising UndefinedTable.
  def self.refuse_retained_kiosk_state!(connection)
    tables = KIOSK_TABLES.select { |table| connection.table_exists?(table) }
    evidence_tables = KIOSK_EVIDENCE_TABLES.select do |table|
      connection.table_exists?(table) &&
        connection.column_exists?(table, :capture_channel) && connection.column_exists?(table, :kiosk_device_id)
    end
    return if tables.empty? && evidence_tables.empty?

    connection.execute("LOCK TABLE #{(evidence_tables + tables).join(', ')} IN ACCESS EXCLUSIVE MODE")
    retained = tables.any? { |table| connection.select_value("SELECT EXISTS (SELECT 1 FROM #{table})") } ||
      evidence_tables.any? do |table|
        connection.select_value("SELECT EXISTS (SELECT 1 FROM #{table} WHERE capture_channel = 'kiosk' OR kiosk_device_id IS NOT NULL)")
      end
    return unless retained

    raise ActiveRecord::IrreversibleMigration, "Timekeeping kiosk history must be retained. Revoke kiosks and roll back application code."
  end

  # Lock events are evidence of guessing and of who unlocked: an unlock is a
  # new row, never an edit or delete of an earlier one.
  def self.lock_events_schema_sql
    <<~SQL
      CREATE OR REPLACE FUNCTION protect_timekeeping_kiosk_lock_events() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        RAISE EXCEPTION 'Timekeeping kiosk lock events are append-only and cannot be changed or deleted'
          USING ERRCODE = 'check_violation';
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_kiosk_lock_events_append_only ON timekeeping_kiosk_lock_events;
      CREATE TRIGGER timekeeping_kiosk_lock_events_append_only
        BEFORE UPDATE OR DELETE ON timekeeping_kiosk_lock_events
        FOR EACH ROW EXECUTE FUNCTION protect_timekeeping_kiosk_lock_events();

      DROP TRIGGER IF EXISTS timekeeping_kiosk_lock_events_no_truncate ON timekeeping_kiosk_lock_events;
      CREATE TRIGGER timekeeping_kiosk_lock_events_no_truncate
        BEFORE TRUNCATE ON timekeeping_kiosk_lock_events
        FOR EACH STATEMENT EXECUTE FUNCTION protect_timekeeping_kiosk_lock_events();
    SQL
  end

  # A company's settings row keeps its company and is never deleted, so a
  # rollback guard can always see that the company chose a mode.
  def self.settings_schema_sql
    <<~SQL
      CREATE OR REPLACE FUNCTION protect_timekeeping_kiosk_settings() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
          RAISE EXCEPTION 'Timekeeping kiosk settings are retained and cannot be deleted'
            USING ERRCODE = 'check_violation';
        END IF;

        IF (NEW.id, NEW.company_id, NEW.created_at) IS DISTINCT FROM (OLD.id, OLD.company_id, OLD.created_at) THEN
          RAISE EXCEPTION 'Timekeeping kiosk settings identity is immutable'
            USING ERRCODE = 'check_violation';
        END IF;

        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_kiosk_settings_identity ON timekeeping_kiosk_settings;
      CREATE TRIGGER timekeeping_kiosk_settings_identity
        BEFORE UPDATE OR DELETE ON timekeeping_kiosk_settings
        FOR EACH ROW EXECUTE FUNCTION protect_timekeeping_kiosk_settings();

      DROP TRIGGER IF EXISTS timekeeping_kiosk_settings_no_truncate ON timekeeping_kiosk_settings;
      CREATE TRIGGER timekeeping_kiosk_settings_no_truncate
        BEFORE TRUNCATE ON timekeeping_kiosk_settings
        FOR EACH STATEMENT EXECUTE FUNCTION protect_timekeeping_kiosk_settings();
    SQL
  end

  # Delivery (p1.08 B4b, spec 8.1 M8). An intent's identity never changes and
  # its outcome is written once; the only update writes it. A manager's Mark
  # handled is append-only.
  def self.delivery_schema_sql
    <<~SQL
      CREATE OR REPLACE FUNCTION protect_timekeeping_kiosk_action_intent() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
          RAISE EXCEPTION 'Timekeeping kiosk action intents are retained and cannot be deleted'
            USING ERRCODE = 'check_violation';
        END IF;

        IF (to_jsonb(NEW) - ARRAY['outcome', 'outcome_reason', 'outcome_attended', 'outcome_at', 'clock_action_id'])
           IS DISTINCT FROM
           (to_jsonb(OLD) - ARRAY['outcome', 'outcome_reason', 'outcome_attended', 'outcome_at', 'clock_action_id']) THEN
          RAISE EXCEPTION 'Timekeeping kiosk action intent identity is immutable'
            USING ERRCODE = 'check_violation';
        END IF;

        IF OLD.outcome IS NOT NULL THEN
          RAISE EXCEPTION 'Timekeeping kiosk action intent outcome is written once'
            USING ERRCODE = 'check_violation';
        END IF;

        IF NEW.outcome IS NULL THEN
          RAISE EXCEPTION 'Timekeeping kiosk action intent updates must write an outcome'
            USING ERRCODE = 'check_violation';
        END IF;

        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_kiosk_action_intents_lifecycle ON timekeeping_kiosk_action_intents;
      CREATE TRIGGER timekeeping_kiosk_action_intents_lifecycle
        BEFORE UPDATE OR DELETE ON timekeeping_kiosk_action_intents
        FOR EACH ROW EXECUTE FUNCTION protect_timekeeping_kiosk_action_intent();

      DROP TRIGGER IF EXISTS timekeeping_kiosk_action_intents_no_truncate ON timekeeping_kiosk_action_intents;
      CREATE TRIGGER timekeeping_kiosk_action_intents_no_truncate
        BEFORE TRUNCATE ON timekeeping_kiosk_action_intents
        FOR EACH STATEMENT EXECUTE FUNCTION protect_timekeeping_kiosk_action_intent();

      CREATE OR REPLACE FUNCTION protect_timekeeping_kiosk_action_intent_reviews() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        RAISE EXCEPTION 'Timekeeping kiosk action intent reviews are append-only and cannot be changed or deleted'
          USING ERRCODE = 'check_violation';
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_kiosk_action_intent_reviews_append_only ON timekeeping_kiosk_action_intent_reviews;
      CREATE TRIGGER timekeeping_kiosk_action_intent_reviews_append_only
        BEFORE UPDATE OR DELETE ON timekeeping_kiosk_action_intent_reviews
        FOR EACH ROW EXECUTE FUNCTION protect_timekeeping_kiosk_action_intent_reviews();

      DROP TRIGGER IF EXISTS timekeeping_kiosk_action_intent_reviews_no_truncate ON timekeeping_kiosk_action_intent_reviews;
      CREATE TRIGGER timekeeping_kiosk_action_intent_reviews_no_truncate
        BEFORE TRUNCATE ON timekeeping_kiosk_action_intent_reviews
        FOR EACH STATEMENT EXECUTE FUNCTION protect_timekeeping_kiosk_action_intent_reviews();
    SQL
  end

  # A worker's "I'm going home now" (p1.08 B4b, spec 8.1 M10) is append-only.
  def self.leaving_reports_schema_sql
    <<~SQL
      CREATE OR REPLACE FUNCTION protect_timekeeping_kiosk_leaving_reports() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        RAISE EXCEPTION 'Timekeeping kiosk leaving reports are append-only and cannot be changed or deleted'
          USING ERRCODE = 'check_violation';
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_kiosk_leaving_reports_append_only ON timekeeping_kiosk_leaving_reports;
      CREATE TRIGGER timekeeping_kiosk_leaving_reports_append_only
        BEFORE UPDATE OR DELETE ON timekeeping_kiosk_leaving_reports
        FOR EACH ROW EXECUTE FUNCTION protect_timekeeping_kiosk_leaving_reports();

      DROP TRIGGER IF EXISTS timekeeping_kiosk_leaving_reports_no_truncate ON timekeeping_kiosk_leaving_reports;
      CREATE TRIGGER timekeeping_kiosk_leaving_reports_no_truncate
        BEFORE TRUNCATE ON timekeeping_kiosk_leaving_reports
        FOR EACH STATEMENT EXECUTE FUNCTION protect_timekeeping_kiosk_leaving_reports();
    SQL
  end

  # The kiosk tables migration installs the guards without lock events,
  # settings, session extension or delivery, which arrive in later
  # migrations; the integrity snapshot includes them.
  def self.schema_sql(include_lock_events: false, include_settings: false, include_session_extension: false,
                      include_delivery: false, include_leaving_reports: false)
    sql = <<~SQL
      CREATE OR REPLACE FUNCTION protect_timekeeping_kiosk_device_lifecycle() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
          RAISE EXCEPTION 'Timekeeping kiosk devices are retained for audit history and cannot be deleted'
            USING ERRCODE = 'check_violation';
        END IF;

        IF (NEW.id, NEW.company_id, NEW.site_id, NEW.module_switch_id, NEW.created_by_user_id, NEW.created_at)
           IS DISTINCT FROM
           (OLD.id, OLD.company_id, OLD.site_id, OLD.module_switch_id, OLD.created_by_user_id, OLD.created_at) THEN
          RAISE EXCEPTION 'Timekeeping kiosk device identity is immutable'
            USING ERRCODE = 'check_violation';
        END IF;

        IF OLD.status = 'revoked' THEN
          RAISE EXCEPTION 'Revoked timekeeping kiosk devices cannot be modified or reactivated'
            USING ERRCODE = 'check_violation';
        END IF;

        IF OLD.status = 'paired' AND NEW.status = 'pending_pairing' THEN
          RAISE EXCEPTION 'Paired timekeeping kiosk devices cannot return to pending pairing'
            USING ERRCODE = 'check_violation';
        END IF;

        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_kiosk_devices_lifecycle ON timekeeping_kiosk_devices;
      CREATE TRIGGER timekeeping_kiosk_devices_lifecycle
        BEFORE UPDATE OR DELETE ON timekeeping_kiosk_devices
        FOR EACH ROW EXECUTE FUNCTION protect_timekeeping_kiosk_device_lifecycle();

      DROP TRIGGER IF EXISTS timekeeping_kiosk_devices_no_truncate ON timekeeping_kiosk_devices;
      CREATE TRIGGER timekeeping_kiosk_devices_no_truncate
        BEFORE TRUNCATE ON timekeeping_kiosk_devices
        FOR EACH STATEMENT EXECUTE FUNCTION protect_timekeeping_kiosk_device_lifecycle();

      CREATE OR REPLACE FUNCTION protect_timekeeping_kiosk_credential_lifecycle() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
          RAISE EXCEPTION 'Timekeeping kiosk worker credentials are retained for audit history and cannot be deleted'
            USING ERRCODE = 'check_violation';
        END IF;

        IF (NEW.id, NEW.company_id, NEW.clock_subject_id, NEW.employee_id, NEW.created_at)
           IS DISTINCT FROM
           (OLD.id, OLD.company_id, OLD.clock_subject_id, OLD.employee_id, OLD.created_at) THEN
          RAISE EXCEPTION 'Timekeeping kiosk worker credential identity is immutable'
            USING ERRCODE = 'check_violation';
        END IF;

        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_kiosk_worker_credentials_lifecycle ON timekeeping_kiosk_worker_credentials;
      CREATE TRIGGER timekeeping_kiosk_worker_credentials_lifecycle
        BEFORE UPDATE OR DELETE ON timekeeping_kiosk_worker_credentials
        FOR EACH ROW EXECUTE FUNCTION protect_timekeeping_kiosk_credential_lifecycle();

      DROP TRIGGER IF EXISTS timekeeping_kiosk_worker_credentials_no_truncate ON timekeeping_kiosk_worker_credentials;
      CREATE TRIGGER timekeeping_kiosk_worker_credentials_no_truncate
        BEFORE TRUNCATE ON timekeeping_kiosk_worker_credentials
        FOR EACH STATEMENT EXECUTE FUNCTION protect_timekeeping_kiosk_credential_lifecycle();

    SQL
    sql += session_lifecycle_sql(extension: include_session_extension || include_delivery, grant: include_delivery)
    sql += lock_events_schema_sql if include_lock_events
    sql += settings_schema_sql if include_settings
    sql += delivery_schema_sql if include_delivery
    sql += leaving_reports_schema_sql if include_leaving_reports
    sql
  end

  # With extension (p1.08 B4a, spec 8.1 M5), an active session's expires_at
  # may move forward, up to 15 minutes from its start. The function never
  # reads the wall clock: expires_at has no time zone, so comparing it with
  # now() would depend on the session's zone and break every spec that uses
  # travel_to. The extend service refuses an expired session under its lock
  # instead. Closing a session changes only status and ended_at.
  #
  # With grant (p1.08 B4b, spec 8.1 M8), the commit grant's digest and expiry
  # join the identity, and its two revoke columns may go from null to a value
  # once, in any status: that is how a PIN reset kills the grant of a session
  # that has already ended. Nothing else about a closed session changes.
  def self.session_lifecycle_sql(extension: false, grant: false)
    expires_new = extension ? "" : ", NEW.expires_at"
    expires_old = extension ? "" : ", OLD.expires_at"
    grant_new = grant ? ", NEW.commit_grant_digest, NEW.commit_grant_expires_at" : ""
    grant_old = grant ? ", OLD.commit_grant_digest, OLD.commit_grant_expires_at" : ""
    revoke_columns = "ARRAY['commit_grant_revoked_at', 'commit_grant_revoked_reason', 'updated_at']"
    revoke_once = if grant
      <<~SQL.gsub(/^(?=.)/, "  ").prepend("\n")
        IF OLD.commit_grant_revoked_at IS NOT NULL
           AND (NEW.commit_grant_revoked_at, NEW.commit_grant_revoked_reason)
               IS DISTINCT FROM (OLD.commit_grant_revoked_at, OLD.commit_grant_revoked_reason) THEN
          RAISE EXCEPTION 'Timekeeping kiosk commit grant revocation is written once'
            USING ERRCODE = 'check_violation';
        END IF;
      SQL
    else
      ""
    end
    closed_revoke = if grant
      <<~SQL.gsub(/^(?=.)/, "    ")
        IF OLD.commit_grant_revoked_at IS NULL AND NEW.commit_grant_revoked_at IS NOT NULL
           AND (to_jsonb(NEW) - #{revoke_columns}) = (to_jsonb(OLD) - #{revoke_columns}) THEN
          RETURN NEW;
        END IF;
      SQL
    else
      ""
    end
    extension_guard = if extension
      <<~SQL.gsub(/^(?=.)/, "  ").prepend("\n")
        IF NEW.expires_at IS DISTINCT FROM OLD.expires_at
           AND NOT (NEW.status = 'active' AND NEW.expires_at > OLD.expires_at
                    AND NEW.expires_at <= OLD.started_at + interval '15 minutes') THEN
          RAISE EXCEPTION 'Timekeeping kiosk session expiry can only move forward, up to 15 minutes from start'
            USING ERRCODE = 'check_violation';
        END IF;
      SQL
    else
      ""
    end

    <<~SQL
      CREATE OR REPLACE FUNCTION protect_timekeeping_kiosk_session_lifecycle() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
          RAISE EXCEPTION 'Timekeeping kiosk sessions are retained for audit history and cannot be deleted'
            USING ERRCODE = 'check_violation';
        END IF;

        IF (NEW.id, NEW.company_id, NEW.kiosk_device_id, NEW.site_id, NEW.clock_subject_id,
            NEW.employee_id, NEW.module_switch_id, NEW.started_at#{expires_new}, NEW.created_at#{grant_new})
           IS DISTINCT FROM
           (OLD.id, OLD.company_id, OLD.kiosk_device_id, OLD.site_id, OLD.clock_subject_id,
            OLD.employee_id, OLD.module_switch_id, OLD.started_at#{expires_old}, OLD.created_at#{grant_old}) THEN
          RAISE EXCEPTION 'Timekeeping kiosk session identity is immutable'
            USING ERRCODE = 'check_violation';
        END IF;
      #{revoke_once}
        IF OLD.status <> 'active' THEN
      #{closed_revoke}    RAISE EXCEPTION 'Closed timekeeping kiosk sessions cannot be modified or reopened'
            USING ERRCODE = 'check_violation';
        END IF;
      #{extension_guard}
        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_kiosk_sessions_lifecycle ON timekeeping_kiosk_sessions;
      CREATE TRIGGER timekeeping_kiosk_sessions_lifecycle
        BEFORE UPDATE OR DELETE ON timekeeping_kiosk_sessions
        FOR EACH ROW EXECUTE FUNCTION protect_timekeeping_kiosk_session_lifecycle();

      DROP TRIGGER IF EXISTS timekeeping_kiosk_sessions_no_truncate ON timekeeping_kiosk_sessions;
      CREATE TRIGGER timekeeping_kiosk_sessions_no_truncate
        BEFORE TRUNCATE ON timekeeping_kiosk_sessions
        FOR EACH STATEMENT EXECUTE FUNCTION protect_timekeeping_kiosk_session_lifecycle();
    SQL
  end
end
