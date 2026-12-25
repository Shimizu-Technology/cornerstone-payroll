# frozen_string_literal: true

require "pg"

# Certified payroll CP-1.5 (docs/certified-payroll/BUILD_PLAN.md, SPEC.md §4.4
# item 12, §6 item 5).
#
# certified_payroll_reports holds one weekly report per project, sequence
# number and revision. The guard keeps a report's identity (project, sequence
# number, revision, week, the revision it supersedes) fixed, lets its figures
# change only while it is a draft, and allows only these status moves:
#
#   draft -> ready_for_signature -> draft (reopened before signing)
#   ready_for_signature -> signed -> submitted
#   signed or submitted -> superseded (a later revision replaces it)
#
# A new row is always a draft. A revision above 0 must name the revision just
# below it, on the same project, sequence number, week and late flag, already
# superseded. A new late report (late_after_report_id) must name a live report
# of the same project with a lower number: it is numbered after it. A
# report is never deleted or truncated: retention (29 CFR 5.5(a)(3)(i)) keeps
# every revision, and CP-1.8a adds the dated retention lock.
#
# CP-1.7 adds the signature table and calls schema_sql with
# require_signature: true: ready_for_signature -> signed then needs exactly one
# certified_payroll_signatures row for the report and its snapshot, and a
# report with a signature can't be reopened to a draft. The CP-1.5 migration
# installs the version without that check, which the CP-1.7 migration's down
# restores.
module CertifiedPayrollReportGuards
  TABLE = "certified_payroll_reports"
  TRIGGER_FUNCTION_NAME = "protect_certified_payroll_reports"
  TRIGGER_FUNCTION_ATTRIBUTES = { security_definer: false, config: [ "search_path=pg_catalog, pg_temp" ] }.freeze
  STATUSES = %w[draft ready_for_signature signed submitted superseded].freeze
  TRANSITIONS = [
    %w[draft ready_for_signature], %w[ready_for_signature draft], %w[ready_for_signature signed],
    %w[signed submitted], %w[signed superseded], %w[submitted superseded]
  ].freeze
  # Fixed from insert on.
  IDENTITY_COLUMNS = %w[
    id company_id project_id payroll_sequence_number revision_number revision_reason supersedes_report_id
    late_after_report_id week_starting_on week_ending_on created_by_user_id created_at
  ].freeze
  # The report's figures: changed only by a rebuild of a draft.
  CONTENT_COLUMNS = %w[
    pay_period_id source_pay_period_ids no_work_performed final_report wd_references_snapshot calculation_snapshot
    snapshot_sha256 built_at built_by_user_id
  ].freeze

  # retention_lock (CP-1.8a): a DELETE is left to the retention lock trigger
  # (CertifiedPayrollRetentionGuards), which refuses it until the report's
  # retention date has passed. TRUNCATE stays refused.
  def self.schema_sql(schema, require_signature: false, retention_lock: false)
    target = PG::Connection.quote_ident(schema)
    identity = IDENTITY_COLUMNS.map { |column| "NEW.#{column}" }.join(", ")
    old_identity = IDENTITY_COLUMNS.map { |column| "OLD.#{column}" }.join(", ")
    content = CONTENT_COLUMNS.map { |column| "NEW.#{column}" }.join(", ")
    old_content = CONTENT_COLUMNS.map { |column| "OLD.#{column}" }.join(", ")
    transitions = TRANSITIONS.map { |from, to| "('#{from}', '#{to}')" }.join(", ")
    <<~SQL
      CREATE OR REPLACE FUNCTION #{TRIGGER_FUNCTION_NAME}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      DECLARE
        v_previous record;
        v_earlier record;#{signature_declaration(require_signature)}
      BEGIN
        IF TG_OP = 'TRUNCATE' OR TG_OP = 'DELETE' THEN#{retention_delete_pass(retention_lock)}
          RAISE EXCEPTION 'certified_report_kept: certified payroll reports are kept; build a new revision instead'
            USING ERRCODE = 'check_violation';
        END IF;

        IF TG_OP = 'INSERT' THEN
          IF NEW.status <> 'draft' THEN
            RAISE EXCEPTION 'certified_report_insert: a new certified payroll report starts as a draft'
              USING ERRCODE = 'check_violation';
          END IF;
          IF NEW.revision_number > 0 THEN
            SELECT company_id, project_id, payroll_sequence_number, revision_number, week_starting_on, late_after_report_id, status
              INTO v_previous
              FROM #{target}.#{TABLE} WHERE id = NEW.supersedes_report_id FOR UPDATE;
            IF NOT FOUND OR v_previous.company_id <> NEW.company_id OR v_previous.project_id <> NEW.project_id
              OR v_previous.payroll_sequence_number <> NEW.payroll_sequence_number
              OR v_previous.revision_number <> NEW.revision_number - 1 OR v_previous.week_starting_on <> NEW.week_starting_on
              OR v_previous.late_after_report_id IS DISTINCT FROM NEW.late_after_report_id
              OR v_previous.status <> 'superseded' THEN
              RAISE EXCEPTION 'certified_report_revision: a revision replaces the superseded revision just below it on the same report number and week'
                USING ERRCODE = 'check_violation';
            END IF;
          ELSIF NEW.late_after_report_id IS NOT NULL THEN
            SELECT company_id, project_id, payroll_sequence_number, status INTO v_earlier
              FROM #{target}.#{TABLE} WHERE id = NEW.late_after_report_id FOR SHARE;
            IF NOT FOUND OR v_earlier.company_id <> NEW.company_id OR v_earlier.project_id <> NEW.project_id
              OR v_earlier.payroll_sequence_number >= NEW.payroll_sequence_number OR v_earlier.status = 'superseded' THEN
              RAISE EXCEPTION 'certified_report_late: a late report names a live report of the same project with a lower number'
                USING ERRCODE = 'check_violation';
            END IF;
          END IF;
          RETURN NEW;
        END IF;

        IF (#{identity}) IS DISTINCT FROM (#{old_identity}) THEN
          RAISE EXCEPTION 'certified_report_identity: a certified payroll report keeps its project, number, revision and week'
            USING ERRCODE = 'check_violation';
        END IF;
        IF NEW.status IS DISTINCT FROM OLD.status AND (OLD.status, NEW.status) NOT IN (#{transitions}) THEN
          RAISE EXCEPTION 'certified_report_status: a % report can''t become %', OLD.status, NEW.status
            USING ERRCODE = 'check_violation';
        END IF;#{signature_check(target, require_signature)}
        IF (#{content}) IS DISTINCT FROM (#{old_content}) AND NOT (OLD.status = 'draft' AND NEW.status = 'draft') THEN
          RAISE EXCEPTION 'certified_report_frozen: only a draft report can be rebuilt; reopen it or build a revision'
            USING ERRCODE = 'check_violation';
        END IF;
        IF (NEW.ready_at, NEW.ready_by_user_id) IS DISTINCT FROM (OLD.ready_at, OLD.ready_by_user_id)
          AND NOT ((OLD.status = 'draft' AND NEW.status = 'ready_for_signature' AND NEW.ready_at IS NOT NULL)
            OR (OLD.status = 'ready_for_signature' AND NEW.status = 'draft' AND NEW.ready_at IS NULL)) THEN
          RAISE EXCEPTION 'certified_report_ready: the ready time changes only when a draft is marked ready or reopened'
            USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS certified_payroll_reports_guard ON #{TABLE};
      CREATE TRIGGER certified_payroll_reports_guard
        BEFORE INSERT OR UPDATE OR DELETE ON #{TABLE}
        FOR EACH ROW EXECUTE FUNCTION #{TRIGGER_FUNCTION_NAME}();

      DROP TRIGGER IF EXISTS certified_payroll_reports_no_truncate ON #{TABLE};
      CREATE TRIGGER certified_payroll_reports_no_truncate
        BEFORE TRUNCATE ON #{TABLE}
        FOR EACH STATEMENT EXECUTE FUNCTION #{TRIGGER_FUNCTION_NAME}();
    SQL
  end

  def self.retention_delete_pass(retention_lock)
    retention_lock ? "\n  IF TG_OP = 'DELETE' THEN\n    RETURN OLD;\n  END IF;" : ""
  end

  def self.signature_declaration(require_signature)
    require_signature ? "\n  v_signatures integer;" : ""
  end

  # A report moves to signed only with its one signature, given for the
  # snapshot it holds; a signed-for report is never reopened.
  def self.signature_check(target, require_signature)
    return "" unless require_signature

    <<~SQL.chomp.gsub(/^/, "  ").prepend("\n")
      IF NEW.status IS DISTINCT FROM OLD.status AND OLD.status = 'ready_for_signature' THEN
        SELECT count(*) INTO v_signatures FROM #{target}.certified_payroll_signatures
          WHERE certified_payroll_report_id = NEW.id AND company_id = NEW.company_id AND snapshot_sha256 = NEW.snapshot_sha256;
        IF NEW.status = 'signed' AND v_signatures <> 1 THEN
          RAISE EXCEPTION 'certified_report_unsigned: a report becomes signed only with its certifying official''s signature'
            USING ERRCODE = 'check_violation';
        END IF;
        IF NEW.status = 'draft' AND v_signatures > 0 THEN
          RAISE EXCEPTION 'certified_report_signed: a signed report can''t be reopened; build a revision instead'
            USING ERRCODE = 'check_violation';
        END IF;
      END IF;
    SQL
  end

  def self.drop_sql
    <<~SQL
      DROP TRIGGER IF EXISTS certified_payroll_reports_no_truncate ON #{TABLE};
      DROP TRIGGER IF EXISTS certified_payroll_reports_guard ON #{TABLE};
      DROP FUNCTION IF EXISTS #{TRIGGER_FUNCTION_NAME}();
    SQL
  end
end
