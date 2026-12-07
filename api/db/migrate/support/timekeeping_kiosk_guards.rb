# frozen_string_literal: true

module TimekeepingKioskGuards
  KIOSK_TABLES = %w[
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

  # The kiosk tables migration installs the guards without lock events or
  # settings, which arrive in later migrations; the integrity snapshot
  # includes them.
  def self.schema_sql(include_lock_events: false, include_settings: false)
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

      CREATE OR REPLACE FUNCTION protect_timekeeping_kiosk_session_lifecycle() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
          RAISE EXCEPTION 'Timekeeping kiosk sessions are retained for audit history and cannot be deleted'
            USING ERRCODE = 'check_violation';
        END IF;

        IF (NEW.id, NEW.company_id, NEW.kiosk_device_id, NEW.site_id, NEW.clock_subject_id,
            NEW.employee_id, NEW.module_switch_id, NEW.started_at, NEW.expires_at, NEW.created_at)
           IS DISTINCT FROM
           (OLD.id, OLD.company_id, OLD.kiosk_device_id, OLD.site_id, OLD.clock_subject_id,
            OLD.employee_id, OLD.module_switch_id, OLD.started_at, OLD.expires_at, OLD.created_at) THEN
          RAISE EXCEPTION 'Timekeeping kiosk session identity is immutable'
            USING ERRCODE = 'check_violation';
        END IF;

        IF OLD.status <> 'active' THEN
          RAISE EXCEPTION 'Closed timekeeping kiosk sessions cannot be modified or reopened'
            USING ERRCODE = 'check_violation';
        END IF;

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
    sql += lock_events_schema_sql if include_lock_events
    sql += settings_schema_sql if include_settings
    sql
  end
end
