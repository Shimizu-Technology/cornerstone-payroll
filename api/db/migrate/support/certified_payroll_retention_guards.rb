# frozen_string_literal: true

require "pg"

# Certified payroll CP-1.8a (docs/certified-payroll/BUILD_PLAN.md, SPEC.md §6
# item 4): the retention lock, 29 CFR 5.5(a)(3)(i) and (iii).
#
# Retention date: max(pay date + 6 years, prime contract completion + 3 years),
# and no date at all (an indefinite hold) while the project has no
# prime_contract_completed_on. certified_payroll_retention_until computes it.
#
# Stored dates, both kept by triggers so the application can't write them:
#
# - certified_payroll_reports.retention_locked_until: from the report's pay
#   date (the latest pay date of its source pay periods; a No Work report has
#   none, so its week ending date stands in) and its project's completion date.
# - certified_payroll_projects.retention_locked_until: from the latest pay date
#   of any of its reports and its completion date.
#
# A report write refreshes its project's date; a change to a project's
# completion date recomputes every report of the project.
#
# The lock: enforce_certified_payroll_retention refuses DELETE of a row that is
# still held, and every TRUNCATE (rows leave one by one, after their date).
# Held means the date is unknown (NULL) or today (UTC date of the database) or
# later. A row whose date has passed is no longer refused by this trigger; the
# table's own guards still apply. Each table's date:
#
#   certified_payroll_reports              the report's own date
#   certified_payroll_signatures           the signed report's date
#   certified_payroll_projects             the project's own date
#   certified_payroll_wage_determinations  the project's date (covers the WD PDF row too)
#   certified_payroll_time_entries         held once its pay period is committed:
#                                          retention date of that pay date and the entry's
#                                          project; a private entry (no project) pay date + 6 years
#
# An unknown table, or a row whose report, project or pay period can't be read,
# is held (fail closed). A later slice that protects a new table adds a WHEN
# branch to the function and its table to RETAINED_TABLES (or a flag like
# include_lines), so DatabaseIntegrity installs and checks its triggers. Phase 3
# adds apprentice enrollments and ratio evidence that way
# (FUTURE_RETAINED_TABLES); project contract and modification documents and OT
# agreements join when their tables exist.
#
# Stored files: certified_payroll_storage_key_held(key) answers whether a
# stored object is a retained record (a signed WH-347 or ink-signed scan, a
# current or replaced WD PDF) whose row is still held. It is SECURITY DEFINER
# with row_security off so it sees every company's rows whatever the caller's
# tenant scope, and returns only a boolean. CertifiedPayroll::RetentionHold
# calls it.
module CertifiedPayrollRetentionGuards
  TRIGGER_FUNCTION_ATTRIBUTES = { security_definer: false, config: [ "search_path=pg_catalog, pg_temp" ] }.freeze
  HELD_KEY_FUNCTION_ATTRIBUTES = { security_definer: true, config: [ "search_path=pg_catalog, pg_temp", "row_security=off" ] }.freeze
  RETENTION_UNTIL = "certified_payroll_retention_until"
  REPORT_PAY_DATE = "certified_payroll_report_pay_date"
  PROJECT_RETENTION_UNTIL = "certified_payroll_project_retention_until"
  SET_REPORT_RETENTION = "set_certified_payroll_report_retention"
  REFRESH_PROJECT_RETENTION = "refresh_certified_payroll_project_retention"
  SET_PROJECT_RETENTION = "set_certified_payroll_project_retention"
  CASCADE_PROJECT_RETENTION = "cascade_certified_payroll_project_retention"
  ENFORCE = "enforce_certified_payroll_retention"
  HELD_KEY = "certified_payroll_storage_key_held"
  HELD_KEY_SIGNATURE = "#{HELD_KEY}(text)".freeze
  FUNCTION_NAMES = [
    RETENTION_UNTIL, REPORT_PAY_DATE, PROJECT_RETENTION_UNTIL, SET_REPORT_RETENTION, REFRESH_PROJECT_RETENTION,
    SET_PROJECT_RETENTION, CASCADE_PROJECT_RETENTION, ENFORCE, HELD_KEY
  ].freeze
  # Functions that run as triggers (SECURITY INVOKER, pinned search_path); the
  # three date helpers are plain SQL functions with the same attributes.
  INVOKER_FUNCTION_NAMES = (FUNCTION_NAMES - [ HELD_KEY ]).freeze
  RETAINED_TABLES = %w[
    certified_payroll_reports
    certified_payroll_signatures
    certified_payroll_projects
    certified_payroll_wage_determinations
    certified_payroll_time_entries
  ].freeze
  # The shared payroll line table (CP-1.8a PR B adds its triggers).
  LINE_TABLE = "payroll_item_certified_lines"
  # Not built yet. Each gets a WHEN branch and its two triggers when its slice lands.
  FUTURE_RETAINED_TABLES = %w[
    certified_payroll_ot_agreements
    certified_payroll_project_documents
    employee_apprentice_enrollments
    certified_payroll_apprentice_ratio_evidence
  ].freeze
  WD_DOCUMENT_AUDIT_ACTION = "certified_payroll_wage_determination#attach_document"
  # The UTC date (the database session's CURRENT_DATE) is compared, never the clock time.
  HELD = "(%<until>s IS NULL OR %<until>s >= CURRENT_DATE)"

  def self.held(expression)
    format(HELD, until: expression)
  end

  def self.tables(include_lines: false)
    include_lines ? RETAINED_TABLES + [ LINE_TABLE ] : RETAINED_TABLES
  end

  def self.lock_trigger(table) = "#{table}_retention_lock"
  def self.truncate_trigger(table) = "#{table}_retention_no_truncate"

  def self.schema_sql(schema, include_lines: false)
    target = PG::Connection.quote_ident(schema)
    <<~SQL
      #{date_functions_sql(target)}
      #{enforce_function_sql(target, include_lines: include_lines)}
      #{tables(include_lines: include_lines).map { |table| lock_triggers_sql(table) }.join("\n")}
      #{held_key_function_sql(schema, target)}
    SQL
  end

  def self.date_functions_sql(target)
    <<~SQL
      CREATE OR REPLACE FUNCTION #{RETENTION_UNTIL}(p_last_pay_date date, p_completed_on date)
      RETURNS date
      LANGUAGE sql
      IMMUTABLE
      SET search_path = pg_catalog, pg_temp
      AS $$
        SELECT CASE WHEN p_completed_on IS NULL THEN NULL
          ELSE greatest((p_last_pay_date + interval '6 years')::date, (p_completed_on + interval '3 years')::date) END
      $$;

      CREATE OR REPLACE FUNCTION #{REPORT_PAY_DATE}(p_company_id bigint, p_pay_period_ids bigint[], p_week_ending_on date)
      RETURNS date
      LANGUAGE sql
      STABLE
      SET search_path = pg_catalog, pg_temp
      AS $$
        SELECT coalesce(
          (SELECT max(pp.pay_date) FROM #{target}.pay_periods pp WHERE pp.company_id = p_company_id AND pp.id = ANY (p_pay_period_ids)),
          p_week_ending_on)
      $$;

      CREATE OR REPLACE FUNCTION #{PROJECT_RETENTION_UNTIL}(p_project_id bigint, p_company_id bigint, p_completed_on date)
      RETURNS date
      LANGUAGE sql
      STABLE
      SET search_path = pg_catalog, pg_temp
      AS $$
        SELECT #{target}.#{RETENTION_UNTIL}(
          (SELECT max(#{target}.#{REPORT_PAY_DATE}(r.company_id, r.source_pay_period_ids, r.week_ending_on))
            FROM #{target}.certified_payroll_reports r WHERE r.project_id = p_project_id AND r.company_id = p_company_id),
          p_completed_on)
      $$;

      CREATE OR REPLACE FUNCTION #{SET_REPORT_RETENTION}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      DECLARE
        v_completed date;
      BEGIN
        -- A project that can't be read leaves the date NULL: held indefinitely.
        SELECT prime_contract_completed_on INTO v_completed
          FROM #{target}.certified_payroll_projects WHERE id = NEW.project_id AND company_id = NEW.company_id;
        NEW.retention_locked_until := #{target}.#{RETENTION_UNTIL}(
          #{target}.#{REPORT_PAY_DATE}(NEW.company_id, NEW.source_pay_period_ids, NEW.week_ending_on), v_completed);
        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS certified_payroll_reports_retention_date ON certified_payroll_reports;
      CREATE TRIGGER certified_payroll_reports_retention_date
        BEFORE INSERT OR UPDATE ON certified_payroll_reports
        FOR EACH ROW EXECUTE FUNCTION #{SET_REPORT_RETENTION}();

      CREATE OR REPLACE FUNCTION #{REFRESH_PROJECT_RETENTION}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      DECLARE
        v_completed date;
        v_until date;
      BEGIN
        -- Lock first, then read: the next statement sees every report committed before the lock was granted.
        SELECT prime_contract_completed_on INTO v_completed
          FROM #{target}.certified_payroll_projects WHERE id = NEW.project_id AND company_id = NEW.company_id FOR UPDATE;
        IF NOT FOUND THEN
          RETURN NULL;
        END IF;
        v_until := #{target}.#{PROJECT_RETENTION_UNTIL}(NEW.project_id, NEW.company_id, v_completed);
        UPDATE #{target}.certified_payroll_projects SET retention_locked_until = v_until
          WHERE id = NEW.project_id AND company_id = NEW.company_id AND retention_locked_until IS DISTINCT FROM v_until;
        RETURN NULL;
      END;
      $$;

      DROP TRIGGER IF EXISTS certified_payroll_reports_retention_refresh ON certified_payroll_reports;
      CREATE TRIGGER certified_payroll_reports_retention_refresh
        AFTER INSERT OR UPDATE ON certified_payroll_reports
        FOR EACH ROW EXECUTE FUNCTION #{REFRESH_PROJECT_RETENTION}();

      CREATE OR REPLACE FUNCTION #{SET_PROJECT_RETENTION}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      BEGIN
        NEW.retention_locked_until := #{target}.#{PROJECT_RETENTION_UNTIL}(NEW.id, NEW.company_id, NEW.prime_contract_completed_on);
        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS certified_payroll_projects_retention_date ON certified_payroll_projects;
      CREATE TRIGGER certified_payroll_projects_retention_date
        BEFORE INSERT OR UPDATE ON certified_payroll_projects
        FOR EACH ROW EXECUTE FUNCTION #{SET_PROJECT_RETENTION}();

      CREATE OR REPLACE FUNCTION #{CASCADE_PROJECT_RETENTION}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      BEGIN
        IF NEW.prime_contract_completed_on IS DISTINCT FROM OLD.prime_contract_completed_on THEN
          -- The reports' own trigger recomputes the value written here.
          UPDATE #{target}.certified_payroll_reports SET retention_locked_until = NULL
            WHERE project_id = NEW.id AND company_id = NEW.company_id;
        END IF;
        RETURN NULL;
      END;
      $$;

      DROP TRIGGER IF EXISTS certified_payroll_projects_retention_cascade ON certified_payroll_projects;
      CREATE TRIGGER certified_payroll_projects_retention_cascade
        AFTER UPDATE OF prime_contract_completed_on ON certified_payroll_projects
        FOR EACH ROW EXECUTE FUNCTION #{CASCADE_PROJECT_RETENTION}();
    SQL
  end

  def self.enforce_function_sql(target, include_lines:)
    <<~SQL
      CREATE OR REPLACE FUNCTION #{ENFORCE}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      DECLARE
        v_until date;
        v_pay_date date;
        v_paid boolean;
        v_completed date;
        v_label text;
      BEGIN
        IF TG_OP = 'TRUNCATE' THEN
          RAISE EXCEPTION 'certified_retention_truncate: % can''t be truncated; certified payroll records are kept for their retention period (29 CFR 5.5(a)(3)) and removed one by one after it', TG_TABLE_NAME
            USING ERRCODE = 'check_violation';
        END IF;

        CASE TG_TABLE_NAME
        WHEN 'certified_payroll_reports' THEN
          v_label := 'certified payroll report';
          v_until := OLD.retention_locked_until;
        WHEN 'certified_payroll_signatures' THEN
          v_label := 'Statement of Compliance signature';
          SELECT retention_locked_until INTO v_until FROM #{target}.certified_payroll_reports
            WHERE id = OLD.certified_payroll_report_id AND company_id = OLD.company_id;
        WHEN 'certified_payroll_projects' THEN
          v_label := 'certified payroll project';
          v_until := OLD.retention_locked_until;
        WHEN 'certified_payroll_wage_determinations' THEN
          v_label := 'wage determination';
          SELECT retention_locked_until INTO v_until FROM #{target}.certified_payroll_projects
            WHERE id = OLD.project_id AND company_id = OLD.company_id;
        #{time_line_branches(target, include_lines: include_lines)}
        ELSE
          RAISE EXCEPTION 'certified_retention_unknown: no retention rule for %; add one before deleting', TG_TABLE_NAME
            USING ERRCODE = 'check_violation';
        END CASE;

        IF v_until IS NULL THEN
          RAISE EXCEPTION 'certified_retention_locked: this % is a certified payroll record kept while its project has no prime contract completion date, and for 6 years after its pay date (29 CFR 5.5(a)(3)); it can''t be deleted', v_label
            USING ERRCODE = 'check_violation';
        END IF;
        IF v_until >= CURRENT_DATE THEN
          RAISE EXCEPTION 'certified_retention_locked: this % is a certified payroll record kept until % (29 CFR 5.5(a)(3)); it can''t be deleted before then', v_label, v_until
            USING ERRCODE = 'check_violation';
        END IF;
        RETURN OLD;
      END;
      $$;
    SQL
  end

  # Time entries and frozen lines: held once their payroll is committed. A
  # pay period that can't be read leaves v_until NULL: held.
  def self.time_line_branches(target, include_lines:)
    branches = [ [ "certified_payroll_time_entries", "certified time entry" ] ]
    branches << [ LINE_TABLE, "certified payroll line" ] if include_lines
    branches.map do |table, label|
      <<~SQL.chomp
        WHEN '#{table}' THEN
          v_label := '#{label}';
          SELECT pay_date, (committed_at IS NOT NULL OR status = 'committed') INTO v_pay_date, v_paid
            FROM #{target}.pay_periods WHERE id = OLD.pay_period_id AND company_id = OLD.company_id;
          IF FOUND AND NOT v_paid THEN
            RETURN OLD;
          END IF;
          IF FOUND AND OLD.project_id IS NULL THEN
            v_until := (v_pay_date + interval '6 years')::date;
          ELSIF FOUND THEN
            SELECT prime_contract_completed_on INTO v_completed FROM #{target}.certified_payroll_projects
              WHERE id = OLD.project_id AND company_id = OLD.company_id;
            v_until := #{target}.#{RETENTION_UNTIL}(v_pay_date, v_completed);
          END IF;
      SQL
    end.join("\n")
  end

  def self.lock_triggers_sql(table)
    <<~SQL
      DROP TRIGGER IF EXISTS #{lock_trigger(table)} ON #{table};
      CREATE TRIGGER #{lock_trigger(table)}
        BEFORE DELETE ON #{table}
        FOR EACH ROW EXECUTE FUNCTION #{ENFORCE}();

      DROP TRIGGER IF EXISTS #{truncate_trigger(table)} ON #{table};
      CREATE TRIGGER #{truncate_trigger(table)}
        BEFORE TRUNCATE ON #{table}
        FOR EACH STATEMENT EXECUTE FUNCTION #{ENFORCE}();
    SQL
  end

  # A key is held while a row that names it is held: a signature's stored
  # document, a WD's current PDF, or a WD PDF recorded by an attach_document
  # audit entry (a replaced PDF). Unknown company in a certified key: held.
  def self.held_key_function_sql(schema, target)
    qualified = "#{target}.#{HELD_KEY_SIGNATURE}"
    <<~SQL
      CREATE OR REPLACE FUNCTION #{HELD_KEY}(p_key text)
      RETURNS boolean
      LANGUAGE plpgsql
      STABLE
      SECURITY DEFINER
      SET search_path = pg_catalog, pg_temp
      SET row_security = off
      AS $$
      DECLARE
        v_company bigint;
      BEGIN
        IF p_key IS NULL OR btrim(p_key) = '' THEN
          RETURN false;
        END IF;
        IF EXISTS (
          SELECT 1 FROM #{target}.certified_payroll_signatures s
            LEFT JOIN #{target}.certified_payroll_reports r ON r.id = s.certified_payroll_report_id AND r.company_id = s.company_id
          WHERE s.pdf_storage_key = p_key AND (r.id IS NULL OR #{held('r.retention_locked_until')})
        ) OR EXISTS (
          SELECT 1 FROM #{target}.certified_payroll_wage_determinations w
            LEFT JOIN #{target}.certified_payroll_projects p ON p.id = w.project_id AND p.company_id = w.company_id
          WHERE w.source_document_storage_key = p_key AND (p.id IS NULL OR #{held('p.retention_locked_until')})
        ) THEN
          RETURN true;
        END IF;
        IF position('certified_payroll/' in p_key) = 0 THEN
          RETURN false;
        END IF;
        v_company := substring(p_key from '(?:^|/)certified_payroll/company_([0-9]{1,18})/')::bigint;
        IF v_company IS NULL THEN
          RETURN true;
        END IF;
        RETURN EXISTS (
          SELECT 1 FROM #{target}.audit_logs a
            LEFT JOIN #{target}.certified_payroll_projects p ON p.company_id = a.company_id
              AND p.id = CASE WHEN a.metadata ->> 'project_id' ~ '^[0-9]{1,18}$' THEN (a.metadata ->> 'project_id')::bigint END
          WHERE a.company_id = v_company AND a.action = '#{WD_DOCUMENT_AUDIT_ACTION}' AND a.metadata ->> 'storage_key' = p_key
            AND (p.id IS NULL OR #{held('p.retention_locked_until')})
        );
      END;
      $$;
      REVOKE ALL ON FUNCTION #{qualified} FROM PUBLIC;
      DO $grant$
      BEGIN
        IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'payroll_app') THEN
          GRANT EXECUTE ON FUNCTION #{qualified} TO payroll_app;
        END IF;
      END
      $grant$;
    SQL
  end

  def self.drop_sql(include_lines: false)
    triggers = tables(include_lines: include_lines).flat_map do |table|
      [ "DROP TRIGGER IF EXISTS #{truncate_trigger(table)} ON #{table};", "DROP TRIGGER IF EXISTS #{lock_trigger(table)} ON #{table};" ]
    end
    <<~SQL
      #{triggers.join("\n")}
      DROP TRIGGER IF EXISTS certified_payroll_projects_retention_cascade ON certified_payroll_projects;
      DROP TRIGGER IF EXISTS certified_payroll_projects_retention_date ON certified_payroll_projects;
      DROP TRIGGER IF EXISTS certified_payroll_reports_retention_refresh ON certified_payroll_reports;
      DROP TRIGGER IF EXISTS certified_payroll_reports_retention_date ON certified_payroll_reports;
      DROP FUNCTION IF EXISTS #{HELD_KEY_SIGNATURE};
      DROP FUNCTION IF EXISTS #{ENFORCE}();
      DROP FUNCTION IF EXISTS #{CASCADE_PROJECT_RETENTION}();
      DROP FUNCTION IF EXISTS #{SET_PROJECT_RETENTION}();
      DROP FUNCTION IF EXISTS #{REFRESH_PROJECT_RETENTION}();
      DROP FUNCTION IF EXISTS #{SET_REPORT_RETENTION}();
      DROP FUNCTION IF EXISTS #{PROJECT_RETENTION_UNTIL}(bigint, bigint, date);
      DROP FUNCTION IF EXISTS #{REPORT_PAY_DATE}(bigint, bigint[], date);
      DROP FUNCTION IF EXISTS #{RETENTION_UNTIL}(date, date);
    SQL
  end
end
