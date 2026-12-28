# frozen_string_literal: true

require "pg"

# Certified payroll CP-1.7 (docs/certified-payroll/BUILD_PLAN.md, SPEC.md §4.4
# item 13, §6 item 2): the Statement of Compliance signature and the people
# allowed to give it.
#
# certified_payroll_certifying_officials: a company's designated certifying
# officials. A designation is never deleted (a signature names it); it can
# only be revoked once, which sets revoked_at and revoked_by_user_id. Every
# other column is fixed from insert.
#
# certified_payroll_signatures: one signature per report, never changed,
# deleted or truncated. A row is accepted only while its report is
# ready_for_signature, for the report's current snapshot, by the user its
# designation names, with that designation not revoked.
module CertifiedPayrollSignatureGuards
  OFFICIALS_TABLE = "certified_payroll_certifying_officials"
  SIGNATURES_TABLE = "certified_payroll_signatures"
  OFFICIAL_FUNCTION_NAME = "protect_certified_payroll_certifying_officials"
  SIGNATURE_FUNCTION_NAME = "protect_certified_payroll_signatures"
  FUNCTION_NAMES = [ OFFICIAL_FUNCTION_NAME, SIGNATURE_FUNCTION_NAME ].freeze
  TRIGGER_FUNCTION_ATTRIBUTES = { security_definer: false, config: [ "search_path=pg_catalog, pg_temp" ] }.freeze
  # Fixed from insert on; revoked_at and revoked_by_user_id change once, from empty.
  OFFICIAL_FIXED_COLUMNS = %w[id company_id user_id title phone email designated_at designated_by_user_id created_at].freeze

  # retention_lock (CP-1.8a): a signature DELETE is left to the retention lock
  # trigger, which refuses it until the signed report's retention date has
  # passed. Updates and TRUNCATE stay refused.
  def self.schema_sql(schema, retention_lock: false)
    target = PG::Connection.quote_ident(schema)
    fixed = OFFICIAL_FIXED_COLUMNS.map { |column| "NEW.#{column}" }.join(", ")
    old_fixed = OFFICIAL_FIXED_COLUMNS.map { |column| "OLD.#{column}" }.join(", ")
    <<~SQL
      CREATE OR REPLACE FUNCTION #{OFFICIAL_FUNCTION_NAME}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      BEGIN
        IF TG_OP = 'TRUNCATE' OR TG_OP = 'DELETE' THEN
          RAISE EXCEPTION 'certified_official_kept: a certifying official designation is kept; revoke it instead'
            USING ERRCODE = 'check_violation';
        END IF;
        IF TG_OP = 'INSERT' THEN
          IF NEW.revoked_at IS NOT NULL OR NEW.revoked_by_user_id IS NOT NULL THEN
            RAISE EXCEPTION 'certified_official_insert: a new designation starts active'
              USING ERRCODE = 'check_violation';
          END IF;
          RETURN NEW;
        END IF;
        IF (#{fixed}) IS DISTINCT FROM (#{old_fixed}) THEN
          RAISE EXCEPTION 'certified_official_fixed: a designation keeps its person, title and contact details; revoke it and designate again'
            USING ERRCODE = 'check_violation';
        END IF;
        IF (NEW.revoked_at, NEW.revoked_by_user_id) IS DISTINCT FROM (OLD.revoked_at, OLD.revoked_by_user_id)
          AND NOT (OLD.revoked_at IS NULL AND NEW.revoked_at IS NOT NULL AND NEW.revoked_by_user_id IS NOT NULL) THEN
          RAISE EXCEPTION 'certified_official_revoked: a designation is revoked once and stays revoked'
            USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS certified_payroll_certifying_officials_guard ON #{OFFICIALS_TABLE};
      CREATE TRIGGER certified_payroll_certifying_officials_guard
        BEFORE INSERT OR UPDATE OR DELETE ON #{OFFICIALS_TABLE}
        FOR EACH ROW EXECUTE FUNCTION #{OFFICIAL_FUNCTION_NAME}();

      DROP TRIGGER IF EXISTS certified_payroll_certifying_officials_no_truncate ON #{OFFICIALS_TABLE};
      CREATE TRIGGER certified_payroll_certifying_officials_no_truncate
        BEFORE TRUNCATE ON #{OFFICIALS_TABLE}
        FOR EACH STATEMENT EXECUTE FUNCTION #{OFFICIAL_FUNCTION_NAME}();

      CREATE OR REPLACE FUNCTION #{SIGNATURE_FUNCTION_NAME}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      DECLARE
        v_report record;
        v_official record;
      BEGIN#{retention_delete_pass(retention_lock)}
        IF TG_OP <> 'INSERT' THEN
          RAISE EXCEPTION 'certified_signature_immutable: a Statement of Compliance signature is never changed or removed; build a revision instead'
            USING ERRCODE = 'check_violation';
        END IF;

        SELECT company_id, status, snapshot_sha256 INTO v_report
          FROM #{target}.certified_payroll_reports WHERE id = NEW.certified_payroll_report_id FOR UPDATE;
        IF NOT FOUND OR v_report.company_id <> NEW.company_id OR v_report.status <> 'ready_for_signature'
          OR v_report.snapshot_sha256 <> NEW.snapshot_sha256 THEN
          RAISE EXCEPTION 'certified_signature_report: a report is signed only while it is ready for signature, for the snapshot reviewed'
            USING ERRCODE = 'check_violation';
        END IF;

        SELECT company_id, user_id, revoked_at INTO v_official
          FROM #{target}.#{OFFICIALS_TABLE} WHERE id = NEW.certifying_official_id FOR SHARE;
        IF NOT FOUND OR v_official.company_id <> NEW.company_id OR v_official.user_id <> NEW.signer_user_id
          OR v_official.revoked_at IS NOT NULL THEN
          RAISE EXCEPTION 'certified_signature_official: only the company''s designated certifying official signs'
            USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS certified_payroll_signatures_guard ON #{SIGNATURES_TABLE};
      CREATE TRIGGER certified_payroll_signatures_guard
        BEFORE INSERT OR UPDATE OR DELETE ON #{SIGNATURES_TABLE}
        FOR EACH ROW EXECUTE FUNCTION #{SIGNATURE_FUNCTION_NAME}();

      DROP TRIGGER IF EXISTS certified_payroll_signatures_no_truncate ON #{SIGNATURES_TABLE};
      CREATE TRIGGER certified_payroll_signatures_no_truncate
        BEFORE TRUNCATE ON #{SIGNATURES_TABLE}
        FOR EACH STATEMENT EXECUTE FUNCTION #{SIGNATURE_FUNCTION_NAME}();
    SQL
  end

  def self.retention_delete_pass(retention_lock)
    retention_lock ? "\n  IF TG_OP = 'DELETE' THEN\n    RETURN OLD;\n  END IF;" : ""
  end

  def self.drop_sql
    <<~SQL
      DROP TRIGGER IF EXISTS certified_payroll_signatures_no_truncate ON #{SIGNATURES_TABLE};
      DROP TRIGGER IF EXISTS certified_payroll_signatures_guard ON #{SIGNATURES_TABLE};
      DROP FUNCTION IF EXISTS #{SIGNATURE_FUNCTION_NAME}();
      DROP TRIGGER IF EXISTS certified_payroll_certifying_officials_no_truncate ON #{OFFICIALS_TABLE};
      DROP TRIGGER IF EXISTS certified_payroll_certifying_officials_guard ON #{OFFICIALS_TABLE};
      DROP FUNCTION IF EXISTS #{OFFICIAL_FUNCTION_NAME}();
    SQL
  end
end
