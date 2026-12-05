# frozen_string_literal: true

module TimekeepingKioskGuards
  def self.schema_sql
    <<~SQL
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
  end
end
