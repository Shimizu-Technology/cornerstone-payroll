# frozen_string_literal: true

module TimekeepingTimeOnlyGuards
  TABLES = %w[timekeeping_time_only_entries timekeeping_time_only_grants].freeze

  # A grant only moves from active to revoked, and a submitted costing entry
  # is evidence: neither row is ever deleted or rewritten.
  def self.schema_sql
    <<~SQL
      CREATE OR REPLACE FUNCTION protect_timekeeping_time_only_grant_lifecycle() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
          RAISE EXCEPTION 'Time-only grants are retained for audit history and cannot be deleted'
            USING ERRCODE = 'check_violation';
        END IF;

        IF (NEW.id, NEW.company_id, NEW.user_id, NEW.grant_reason, NEW.granted_by_user_id, NEW.granted_at, NEW.created_at)
           IS DISTINCT FROM
           (OLD.id, OLD.company_id, OLD.user_id, OLD.grant_reason, OLD.granted_by_user_id, OLD.granted_at, OLD.created_at) THEN
          RAISE EXCEPTION 'Time-only grant identity is immutable'
            USING ERRCODE = 'check_violation';
        END IF;

        IF OLD.status = 'revoked' THEN
          RAISE EXCEPTION 'Revoked time-only grants cannot be modified or reactivated'
            USING ERRCODE = 'check_violation';
        END IF;

        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_time_only_grants_lifecycle ON timekeeping_time_only_grants;
      CREATE TRIGGER timekeeping_time_only_grants_lifecycle
        BEFORE UPDATE OR DELETE ON timekeeping_time_only_grants
        FOR EACH ROW EXECUTE FUNCTION protect_timekeeping_time_only_grant_lifecycle();

      DROP TRIGGER IF EXISTS timekeeping_time_only_grants_no_truncate ON timekeeping_time_only_grants;
      CREATE TRIGGER timekeeping_time_only_grants_no_truncate
        BEFORE TRUNCATE ON timekeeping_time_only_grants
        FOR EACH STATEMENT EXECUTE FUNCTION protect_timekeeping_time_only_grant_lifecycle();

      CREATE OR REPLACE FUNCTION protect_timekeeping_time_only_entries() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        RAISE EXCEPTION 'Time-only entries are append-only evidence and cannot be changed or deleted'
          USING ERRCODE = 'check_violation';
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_time_only_entries_append_only ON timekeeping_time_only_entries;
      CREATE TRIGGER timekeeping_time_only_entries_append_only
        BEFORE UPDATE OR DELETE ON timekeeping_time_only_entries
        FOR EACH ROW EXECUTE FUNCTION protect_timekeeping_time_only_entries();

      DROP TRIGGER IF EXISTS timekeeping_time_only_entries_no_truncate ON timekeeping_time_only_entries;
      CREATE TRIGGER timekeeping_time_only_entries_no_truncate
        BEFORE TRUNCATE ON timekeeping_time_only_entries
        FOR EACH STATEMENT EXECUTE FUNCTION protect_timekeeping_time_only_entries();
    SQL
  end
end
