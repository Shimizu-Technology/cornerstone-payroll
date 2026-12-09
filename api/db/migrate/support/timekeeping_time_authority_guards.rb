# frozen_string_literal: true

# Retention guards for native-time switch dates (p2.07). Installed by the
# migration and re-installed on every schema load through
# DatabaseIntegrity.snapshot_sql.
module TimekeepingTimeAuthorityGuards
  TABLES = %w[timekeeping_time_authority_boundaries].freeze

  def self.schema_sql
    <<~SQL
      -- A switch date is kept as recorded. The only change is retiring it
      -- once, with who, when and why; nothing is deleted.
      CREATE OR REPLACE FUNCTION protect_timekeeping_time_authority_boundary() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
          RAISE EXCEPTION 'Native time switch dates are retained and cannot be deleted'
            USING ERRCODE = 'check_violation';
        END IF;

        IF (NEW.id, NEW.company_id, NEW.subject_kind, NEW.tax_user_id, NEW.user_id, NEW.effective_on, NEW.reason,
            NEW.set_by_user_id, NEW.created_at)
           IS DISTINCT FROM
           (OLD.id, OLD.company_id, OLD.subject_kind, OLD.tax_user_id, OLD.user_id, OLD.effective_on, OLD.reason,
            OLD.set_by_user_id, OLD.created_at) THEN
          RAISE EXCEPTION 'Native time switch date identity is immutable'
            USING ERRCODE = 'check_violation';
        END IF;

        IF OLD.status <> 'active' OR NEW.status <> 'retired' THEN
          RAISE EXCEPTION 'A native time switch date can only be retired once'
            USING ERRCODE = 'check_violation';
        END IF;

        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_time_authority_boundaries_retention ON timekeeping_time_authority_boundaries;
      CREATE TRIGGER timekeeping_time_authority_boundaries_retention
        BEFORE UPDATE OR DELETE ON timekeeping_time_authority_boundaries
        FOR EACH ROW EXECUTE FUNCTION protect_timekeeping_time_authority_boundary();

      DROP TRIGGER IF EXISTS timekeeping_time_authority_boundaries_no_truncate ON timekeeping_time_authority_boundaries;
      CREATE TRIGGER timekeeping_time_authority_boundaries_no_truncate
        BEFORE TRUNCATE ON timekeeping_time_authority_boundaries
        FOR EACH STATEMENT EXECUTE FUNCTION protect_timekeeping_time_authority_boundary();
    SQL
  end
end
