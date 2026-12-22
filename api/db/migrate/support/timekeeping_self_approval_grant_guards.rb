# frozen_string_literal: true

# Retention guards for per-approver self-approval grants. Installed by the
# migration and re-installed on every schema load through
# DatabaseIntegrity.snapshot_sql.
module TimekeepingSelfApprovalGrantGuards
  TABLE = "timekeeping_self_approval_grants"

  # A grant is only ever revoked, once. Who it is for, who gave it and why
  # never change, and no grant is deleted.
  def self.schema_sql
    <<~SQL
      CREATE OR REPLACE FUNCTION protect_timekeeping_self_approval_grant_lifecycle() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
          RAISE EXCEPTION 'Self-approval grants are retained for audit history and cannot be deleted; revoke them instead'
            USING ERRCODE = 'check_violation';
        END IF;

        IF (NEW.id, NEW.company_id, NEW.user_id, NEW.grant_reason, NEW.granted_by_user_id, NEW.granted_at, NEW.created_at)
           IS DISTINCT FROM
           (OLD.id, OLD.company_id, OLD.user_id, OLD.grant_reason, OLD.granted_by_user_id, OLD.granted_at, OLD.created_at) THEN
          RAISE EXCEPTION 'Self-approval grant facts are immutable; revoke it and grant again instead'
            USING ERRCODE = 'check_violation';
        END IF;

        IF OLD.revoked_at IS NOT NULL THEN
          RAISE EXCEPTION 'Revoked self-approval grants cannot be modified or reactivated'
            USING ERRCODE = 'check_violation';
        END IF;

        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_self_approval_grants_lifecycle ON timekeeping_self_approval_grants;
      CREATE TRIGGER timekeeping_self_approval_grants_lifecycle
        BEFORE UPDATE OR DELETE ON timekeeping_self_approval_grants
        FOR EACH ROW EXECUTE FUNCTION protect_timekeeping_self_approval_grant_lifecycle();

      DROP TRIGGER IF EXISTS timekeeping_self_approval_grants_no_truncate ON timekeeping_self_approval_grants;
      CREATE TRIGGER timekeeping_self_approval_grants_no_truncate
        BEFORE TRUNCATE ON timekeeping_self_approval_grants
        FOR EACH STATEMENT EXECUTE FUNCTION protect_timekeeping_self_approval_grant_lifecycle();
    SQL
  end
end
