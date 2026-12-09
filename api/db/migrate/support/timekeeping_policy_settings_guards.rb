# frozen_string_literal: true

# Company timekeeping policy (p1.08 B5, defaults-policy-research-memo 3.1). One
# row per company; its own rollback guard, separate from the kiosk tables,
# because the long-break rule also governs the phone clock and recovery.
module TimekeepingPolicySettingsGuards
  TABLE = "timekeeping_policy_settings"

  # Runs before any destructive step of the rollback, so a database where any
  # company saved a policy keeps the table and only application code rolls
  # back. Expects the caller's lock_timeout and row_security settings.
  def self.refuse_retained_policy_settings!(connection)
    return unless connection.table_exists?(TABLE)

    connection.execute("LOCK TABLE #{TABLE} IN ACCESS EXCLUSIVE MODE")
    return unless connection.select_value("SELECT EXISTS (SELECT 1 FROM #{TABLE})")

    raise ActiveRecord::IrreversibleMigration,
      "Timekeeping policy settings must be retained. Roll back application code instead."
  end

  # A company's row keeps its company and is never deleted, so the audit log
  # always points at a live row. Every update moves version up by exactly one,
  # which is what a stale editor's expected_version is checked against.
  def self.schema_sql
    <<~SQL
      CREATE OR REPLACE FUNCTION protect_timekeeping_policy_settings() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
          RAISE EXCEPTION 'Timekeeping policy settings are retained and cannot be deleted'
            USING ERRCODE = 'check_violation';
        END IF;

        IF (NEW.id, NEW.company_id, NEW.created_at) IS DISTINCT FROM (OLD.id, OLD.company_id, OLD.created_at) THEN
          RAISE EXCEPTION 'Timekeeping policy settings identity is immutable'
            USING ERRCODE = 'check_violation';
        END IF;

        IF NEW.version IS DISTINCT FROM OLD.version + 1 THEN
          RAISE EXCEPTION 'Timekeeping policy settings version must increase by one on every change'
            USING ERRCODE = 'check_violation';
        END IF;

        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_policy_settings_identity ON timekeeping_policy_settings;
      CREATE TRIGGER timekeeping_policy_settings_identity
        BEFORE UPDATE OR DELETE ON timekeeping_policy_settings
        FOR EACH ROW EXECUTE FUNCTION protect_timekeeping_policy_settings();

      DROP TRIGGER IF EXISTS timekeeping_policy_settings_no_truncate ON timekeeping_policy_settings;
      CREATE TRIGGER timekeeping_policy_settings_no_truncate
        BEFORE TRUNCATE ON timekeeping_policy_settings
        FOR EACH STATEMENT EXECUTE FUNCTION protect_timekeeping_policy_settings();
    SQL
  end
end
