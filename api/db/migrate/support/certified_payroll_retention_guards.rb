# frozen_string_literal: true

require "pg"

# Certified payroll CP-1.8a (docs/certified-payroll/BUILD_PLAN.md, SPEC.md §6
# item 4): the retention lock, 29 CFR 5.5(a)(3)(i) and (iii).
#
# Retention date: max(pay date + 6 years, prime contract completion + 3 years),
# and no date at all (an indefinite hold) while the project has no
# prime_contract_completed_on. certified_payroll_retention_until computes it.
#
# N years after Feb 29 is Mar 1 when that year has no Feb 29
# (certified_payroll_years_after). A missing input gives no date (held).
#
# Stored dates, both kept by triggers so the application can't write them:
#
# - certified_payroll_reports.retention_locked_until: from the report's pay
#   date (the latest pay date of its source pay periods; a No Work report has
#   none, so its week ending date stands in; a source pay period that can't be
#   read gives no date) and its project's completion date.
# - certified_payroll_projects.retention_locked_until: from the latest pay date
#   of its reports and of its hours on committed payrolls (so the project and
#   its wage determinations are held before any report exists) and its
#   completion date; completion + 3 years when it has neither; no date when
#   any report has no pay date.
#
# A report write refreshes its project's date; a change to a project's
# completion date recomputes every report of the project; a change to a pay
# period's pay date or committed state (a pay date correction, a commit)
# recomputes the reports built from it and the projects with hours on it.
#
# The lock: enforce_certified_payroll_retention refuses DELETE of a row that is
# still held, and every TRUNCATE (rows leave one by one, after their date).
# Held means the date is unknown (NULL) or today (UTC date of the database) or
# later. A row whose date has passed is no longer refused by this trigger; the
# table's own guards still apply. Each table's date:
#
#   certified_payroll_reports              the report's own date
#   certified_payroll_signatures           the latest date of the report's chain: every
#                                          revision of its report number, and any late
#                                          report filed after one of them
#   certified_payroll_projects             the project's own date
#   certified_payroll_wage_determinations  the project's date (covers the WD PDF row too);
#                                          refused while frozen payroll lines name it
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
# current or replaced WD PDF) whose row is still held. A key that isn't in the
# canonical shape StagingStoragePolicy writes (an empty, "." or ".." segment,
# a leading or doubled slash, a backslash, %, ?, # or a control character) is
# held: a storage backend may resolve it to a retained object. So is a key
# with a trailing slash (File.expand_path drops it), and a key that mentions
# certified_payroll/ in any case and has an uppercase letter anywhere (a
# case-insensitive filesystem resolves it to the lowercase file) or doesn't
# name its company in the canonical form (certified_payroll/company_<id>/...). It is SECURITY DEFINER with row_security off so
# it sees every company's rows whatever the caller's tenant scope, and returns
# only a boolean; db/rls_runtime_role.sql grants it to payroll_app.
# CertifiedPayroll::RetentionHold calls it.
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
  YEARS_AFTER = "certified_payroll_years_after"
  REPORT_CHAIN_UNTIL = "certified_payroll_report_chain_until"
  REFRESH_PAY_PERIOD_RETENTION = "refresh_certified_payroll_pay_period_retention"
  PAY_PERIOD_TRIGGER = "pay_periods_certified_retention_refresh"
  ENFORCE = "enforce_certified_payroll_retention"
  HELD_KEY = "certified_payroll_storage_key_held"
  HELD_KEY_SIGNATURE = "#{HELD_KEY}(text)".freeze
  FUNCTION_NAMES = [
    YEARS_AFTER, RETENTION_UNTIL, REPORT_PAY_DATE, PROJECT_RETENTION_UNTIL, REPORT_CHAIN_UNTIL, SET_REPORT_RETENTION,
    REFRESH_PROJECT_RETENTION, SET_PROJECT_RETENTION, CASCADE_PROJECT_RETENTION, REFRESH_PAY_PERIOD_RETENTION, ENFORCE,
    HELD_KEY
  ].freeze
  # Functions that run as triggers (SECURITY INVOKER, pinned search_path); the
  # date helpers are plain SQL functions with the same attributes.
  INVOKER_FUNCTION_NAMES = (FUNCTION_NAMES - [ HELD_KEY ]).freeze
  RETAINED_TABLES = %w[
    certified_payroll_reports
    certified_payroll_signatures
    certified_payroll_projects
    certified_payroll_wage_determinations
    certified_payroll_time_entries
  ].freeze
  # The shared payroll line table (CP-1.8a PR B adds its triggers, include_lines: true).
  LINE_TABLE = "payroll_item_certified_lines"
  # Not built yet. Each gets a WHEN branch and its two triggers when its slice lands.
  FUTURE_RETAINED_TABLES = %w[
    certified_payroll_ot_agreements
    certified_payroll_project_documents
    employee_apprentice_enrollments
    certified_payroll_apprentice_ratio_evidence
  ].freeze
  WD_DOCUMENT_AUDIT_ACTION = "certified_payroll_wage_determination#attach_document"
  # Today's UTC date, whatever the session's TimeZone (a session can SET it).
  # Dates are compared, never the clock time.
  TODAY = "(now() AT TIME ZONE 'UTC')::date"
  HELD = "(%<until>s IS NULL OR %<until>s >= #{TODAY})".freeze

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
      CREATE OR REPLACE FUNCTION #{YEARS_AFTER}(p_date date, p_years integer)
      RETURNS date
      LANGUAGE sql
      IMMUTABLE
      SET search_path = pg_catalog, pg_temp
      AS $$
        SELECT CASE WHEN to_char(p_date, 'MM-DD') = '02-29'
            AND to_char((p_date + make_interval(years => p_years))::date, 'MM-DD') = '02-28'
          THEN (p_date + make_interval(years => p_years))::date + 1
          ELSE (p_date + make_interval(years => p_years))::date END
      $$;

      CREATE OR REPLACE FUNCTION #{RETENTION_UNTIL}(p_last_pay_date date, p_completed_on date)
      RETURNS date
      LANGUAGE sql
      IMMUTABLE
      SET search_path = pg_catalog, pg_temp
      AS $$
        SELECT CASE WHEN p_completed_on IS NULL OR p_last_pay_date IS NULL THEN NULL
          ELSE greatest(#{target}.#{YEARS_AFTER}(p_last_pay_date, 6), #{target}.#{YEARS_AFTER}(p_completed_on, 3)) END
      $$;

      -- The week ending date stands in only for a No Work report (no source pay
      -- periods). Otherwise every source pay period must be read, or no date.
      CREATE OR REPLACE FUNCTION #{REPORT_PAY_DATE}(p_company_id bigint, p_pay_period_ids bigint[], p_week_ending_on date)
      RETURNS date
      LANGUAGE sql
      STABLE
      SET search_path = pg_catalog, pg_temp
      AS $$
        SELECT CASE
          WHEN coalesce(cardinality(p_pay_period_ids), 0) = 0 THEN p_week_ending_on
          WHEN array_position(p_pay_period_ids, NULL) IS NOT NULL THEN NULL
          ELSE (SELECT CASE WHEN count(pp.id) = (SELECT count(DISTINCT i) FROM unnest(p_pay_period_ids) i)
                AND bool_and(pp.pay_date IS NOT NULL) THEN max(pp.pay_date) END
            FROM #{target}.pay_periods pp WHERE pp.company_id = p_company_id AND pp.id = ANY (p_pay_period_ids))
        END
      $$;

      CREATE OR REPLACE FUNCTION #{PROJECT_RETENTION_UNTIL}(p_project_id bigint, p_company_id bigint, p_completed_on date)
      RETURNS date
      LANGUAGE sql
      STABLE
      SET search_path = pg_catalog, pg_temp
      AS $$
        WITH pay_dates AS (
          SELECT #{target}.#{REPORT_PAY_DATE}(r.company_id, r.source_pay_period_ids, r.week_ending_on) AS pay_date
            FROM #{target}.certified_payroll_reports r WHERE r.project_id = p_project_id AND r.company_id = p_company_id
          UNION ALL
          SELECT DISTINCT pp.pay_date FROM #{target}.certified_payroll_time_entries e
            JOIN #{target}.pay_periods pp ON pp.id = e.pay_period_id AND pp.company_id = e.company_id
            WHERE e.project_id = p_project_id AND e.company_id = p_company_id
              AND (pp.committed_at IS NOT NULL OR pp.status = 'committed')
        )
        SELECT CASE
          WHEN NOT EXISTS (SELECT 1 FROM pay_dates) THEN #{target}.#{YEARS_AFTER}(p_completed_on, 3)
          WHEN EXISTS (SELECT 1 FROM pay_dates WHERE pay_date IS NULL) THEN NULL
          ELSE #{target}.#{RETENTION_UNTIL}((SELECT max(pay_date) FROM pay_dates), p_completed_on)
        END
      $$;

      -- A report's signature and signed PDF are kept as long as any revision of
      -- its report number, or a late report filed after one of them. No date
      -- (held) if the report can't be read or any of them has none.
      CREATE OR REPLACE FUNCTION #{REPORT_CHAIN_UNTIL}(p_report_id bigint, p_company_id bigint)
      RETURNS date
      LANGUAGE sql
      STABLE
      SET search_path = pg_catalog, pg_temp
      AS $$
        WITH base AS (
          SELECT company_id, project_id, payroll_sequence_number FROM #{target}.certified_payroll_reports
            WHERE id = p_report_id AND company_id = p_company_id
        ), chain AS (
          SELECT c.id, c.retention_locked_until FROM #{target}.certified_payroll_reports c JOIN base b
            ON c.company_id = b.company_id AND c.project_id = b.project_id AND c.payroll_sequence_number = b.payroll_sequence_number
        ), related AS (
          SELECT retention_locked_until FROM chain
          UNION ALL
          SELECT l.retention_locked_until FROM #{target}.certified_payroll_reports l JOIN chain c
            ON l.late_after_report_id = c.id AND l.company_id = p_company_id
        )
        SELECT CASE WHEN NOT EXISTS (SELECT 1 FROM base) OR bool_or(retention_locked_until IS NULL) THEN NULL
          ELSE max(retention_locked_until) END FROM related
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
        -- FOR UPDATE, the lock the project refresh after this takes: one lock order.
        SELECT prime_contract_completed_on INTO v_completed
          FROM #{target}.certified_payroll_projects WHERE id = NEW.project_id AND company_id = NEW.company_id FOR UPDATE;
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

      -- A pay date correction or a commit (or reopening): the reports built
      -- from the pay period and the projects with hours on it recompute their
      -- dates (their own triggers write the value). Nothing for a period that
      -- is committed neither before nor after (reports are built only from
      -- committed payrolls, and only committed hours count). The projects are
      -- locked first, in id order, then the reports: the order every other
      -- path takes (project, then its reports). Index lookups only when
      -- nothing is certified.
      CREATE OR REPLACE FUNCTION #{REFRESH_PAY_PERIOD_RETENTION}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      DECLARE
        v_old_committed boolean := OLD.committed_at IS NOT NULL OR OLD.status = 'committed';
        v_new_committed boolean := NEW.committed_at IS NOT NULL OR NEW.status = 'committed';
      BEGIN
        IF NOT v_old_committed AND NOT v_new_committed THEN
          RETURN NULL;
        END IF;
        IF ROW(NEW.pay_date, v_new_committed) IS NOT DISTINCT FROM ROW(OLD.pay_date, v_old_committed) THEN
          RETURN NULL;
        END IF;
        PERFORM 1 FROM #{target}.certified_payroll_projects
          WHERE company_id = NEW.company_id AND id IN (
            SELECT r.project_id FROM #{target}.certified_payroll_reports r
              WHERE r.company_id = NEW.company_id AND (r.pay_period_id = NEW.id OR r.source_pay_period_ids @> ARRAY[NEW.id])
            UNION
            SELECT e.project_id FROM #{target}.certified_payroll_time_entries e
              WHERE e.pay_period_id = NEW.id AND e.company_id = NEW.company_id AND e.project_id IS NOT NULL)
          ORDER BY id
          FOR UPDATE;
        UPDATE #{target}.certified_payroll_reports SET retention_locked_until = NULL
          WHERE company_id = NEW.company_id AND (pay_period_id = NEW.id OR source_pay_period_ids @> ARRAY[NEW.id]);
        UPDATE #{target}.certified_payroll_projects SET retention_locked_until = NULL
          WHERE company_id = NEW.company_id AND id IN (
            SELECT e.project_id FROM #{target}.certified_payroll_time_entries e
              WHERE e.pay_period_id = NEW.id AND e.company_id = NEW.company_id AND e.project_id IS NOT NULL);
        RETURN NULL;
      END;
      $$;

      DROP TRIGGER IF EXISTS #{PAY_PERIOD_TRIGGER} ON pay_periods;
      CREATE TRIGGER #{PAY_PERIOD_TRIGGER}
        AFTER UPDATE OF pay_date, status, committed_at ON pay_periods
        FOR EACH ROW EXECUTE FUNCTION #{REFRESH_PAY_PERIOD_RETENTION}();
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
          v_until := #{target}.#{REPORT_CHAIN_UNTIL}(OLD.certified_payroll_report_id, OLD.company_id);
        WHEN 'certified_payroll_projects' THEN
          v_label := 'certified payroll project';
          v_until := OLD.retention_locked_until;
        WHEN 'certified_payroll_wage_determinations' THEN
          v_label := 'wage determination';
          IF EXISTS (SELECT 1 FROM #{target}.payroll_item_certified_lines l
              WHERE l.company_id = OLD.company_id AND l.wage_determination_ids @> ARRAY[OLD.id]) THEN
            RAISE EXCEPTION 'certified_retention_locked: this wage determination is named by frozen certified payroll lines and is kept as long as they are (29 CFR 5.5(a)(3)); it can''t be deleted'
              USING ERRCODE = 'check_violation';
          END IF;
          SELECT retention_locked_until INTO v_until FROM #{target}.certified_payroll_projects
            WHERE id = OLD.project_id AND company_id = OLD.company_id;
        #{time_line_branches(target, include_lines: include_lines)}
        ELSE
          RAISE EXCEPTION 'certified_retention_unknown: no retention rule for %; add one before deleting', TG_TABLE_NAME
            USING ERRCODE = 'check_violation';
        END CASE;

        IF v_until IS NULL THEN
          RAISE EXCEPTION 'certified_retention_locked: this % is a certified payroll record kept while its project has no prime contract completion date (or a date it depends on can''t be read), and for 6 years after its pay date (29 CFR 5.5(a)(3)); it can''t be deleted', v_label
            USING ERRCODE = 'check_violation';
        END IF;
        IF v_until >= #{TODAY} THEN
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
            v_until := #{target}.#{YEARS_AFTER}(v_pay_date, 6);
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
  # document (its report chain's date), a WD's current PDF, or a WD PDF
  # recorded by an attach_document audit entry, as attached or as replaced.
  # Non-canonical, or certified without a canonical company: held.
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
        IF p_key ~ '[%?#[:cntrl:]]' OR position(chr(92) in p_key) > 0 OR left(p_key, 1) = '/' OR right(p_key, 1) = '/'
          OR position('//' in p_key) > 0 OR p_key ~ '(^|/)[.][.]?(/|$)' THEN
          RETURN true;
        END IF;
        IF EXISTS (
          SELECT 1 FROM #{target}.certified_payroll_signatures s
            LEFT JOIN #{target}.certified_payroll_reports r ON r.id = s.certified_payroll_report_id AND r.company_id = s.company_id
          WHERE s.pdf_storage_key = p_key AND (r.id IS NULL OR #{held("#{target}.#{REPORT_CHAIN_UNTIL}(r.id, r.company_id)")})
        ) OR EXISTS (
          SELECT 1 FROM #{target}.certified_payroll_wage_determinations w
            LEFT JOIN #{target}.certified_payroll_projects p ON p.id = w.project_id AND p.company_id = w.company_id
          WHERE w.source_document_storage_key = p_key AND (p.id IS NULL OR #{held('p.retention_locked_until')})
        ) THEN
          RETURN true;
        END IF;
        IF position('certified_payroll/' in lower(p_key)) = 0 THEN
          RETURN false;
        END IF;
        -- The app writes certified keys in lowercase. An uppercase letter
        -- anywhere can name the same file on a case-insensitive filesystem.
        IF p_key <> lower(p_key) THEN
          RETURN true;
        END IF;
        v_company := substring(p_key from '(?:^|/)certified_payroll/company_([0-9]{1,18})/')::bigint;
        IF v_company IS NULL THEN
          RETURN true;
        END IF;
        RETURN EXISTS (
          SELECT 1 FROM #{target}.audit_logs a
            LEFT JOIN #{target}.certified_payroll_projects p ON p.company_id = a.company_id
              AND p.id = CASE WHEN a.metadata ->> 'project_id' ~ '^[0-9]{1,18}$' THEN (a.metadata ->> 'project_id')::bigint END
          WHERE a.company_id = v_company AND a.action = '#{WD_DOCUMENT_AUDIT_ACTION}'
            AND (a.metadata ->> 'storage_key' = p_key OR a.metadata -> 'replaced' ->> 'storage_key' = p_key)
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

  # CP-1.8a PR B: an employee who appears on certified payroll that is still
  # held can't be deleted, and their basic record fields can't be cleared.
  # "Appears on" (certified_payroll_employee_hold): a frozen project line of
  # theirs on a report's project, week and pay period while that report is
  # held, or a frozen project line on a committed payroll while the line
  # itself is held (its pay date and project completion date), so the hold
  # starts before any report is built.
  #
  # A plain edit costs no query: the UPDATE trigger fires only for these
  # columns and returns at once unless one of them goes from a value to
  # blank. Blank means NULL or only whitespace, with whitespace as Ruby's
  # String#blank? reads it (the 25 Unicode White_Space codepoints, as in
  # Employee's hire-date check), not btrim's default of an ASCII space. A
  # blank SSN can also be the encryption envelope of '' (a raw write that
  # skips the model's normalization), whatever its key order or spacing. A middle name or second
  # address line can be cleared (a worker moves out of an apartment); the
  # retained reports keep their own frozen copy. A DELETE probes the lines'
  # (company_id, employee_id, ...) index, so an employee with no certified
  # lines is answered by empty index lookups. A changed value (a move, a
  # corrected name) stays allowed, and certified hours and frozen lines keep
  # the classification history (the retention lock above).
  EMPLOYEE_FUNCTION_NAME = "protect_certified_retained_employees"
  EMPLOYEE_HOLD_FUNCTION = "certified_payroll_employee_hold"
  EMPLOYEE_DELETE_TRIGGER = "employees_certified_retention"
  EMPLOYEE_FIELDS_TRIGGER = "employees_certified_retention_fields"
  EMPLOYEE_BASIC_FIELDS = %w[first_name last_name ssn_encrypted address_line1 city state zip phone email].freeze
  # Ruby's String#blank? whitespace: the 25 Unicode White_Space codepoints.
  WHITESPACE = %q(E' \t\n\u000B\f\r\u0085\u00A0\u1680\u2000\u2001\u2002\u2003\u2004\u2005\u2006\u2007\u2008\u2009\u200A\u2028\u2029\u202F\u205F\u3000')
  # ActiveRecord encryption's message for an empty string: a JSON object
  # whose "p" (payload) is "". certified_payroll_ssn_blank parses it as JSON
  # (IS JSON needs PostgreSQL 16; CI runs 16 and production 17), so key
  # order, spacing and escaped key names ("\u0070") all count, and a
  # duplicate key reads as the last one, as Ruby's JSON.parse does when the
  # model decrypts it. Some text passes IS JSON OBJECT but can't be cast to
  # jsonb: a \u0000 escape (22P05), an unpaired surrogate such as \uD800
  # (22P02) and a number out of range such as 1e999999 (22003), all
  # data_exception. Such an old value counts as a value, so it can be
  # overwritten with a real SSN; such a new value counts as blank, so a held
  # employee is refused and anyone else saves. The trigger reads the SSN
  # only when the SSN itself changes.
  EMPLOYEE_SSN_BLANK_FUNCTION = "certified_payroll_ssn_blank"
  EMPLOYEE_MESSAGE = "certified_retention_employee: this employee appears on a certified payroll report kept"

  def self.employee_blank(record, column)
    "nullif(btrim(#{record}.#{column}, #{WHITESPACE}), '') IS NULL"
  end

  def self.employee_cleared(target, column)
    if column == "ssn_encrypted"
      return "CASE WHEN OLD.#{column} IS DISTINCT FROM NEW.#{column} " \
        "THEN NOT #{target}.#{EMPLOYEE_SSN_BLANK_FUNCTION}(OLD.#{column}, false) " \
        "AND #{target}.#{EMPLOYEE_SSN_BLANK_FUNCTION}(NEW.#{column}, true) ELSE false END"
    end

    "(NOT #{employee_blank('OLD', column)} AND #{employee_blank('NEW', column)})"
  end

  def self.employee_schema_sql(schema)
    target = PG::Connection.quote_ident(schema)
    cleared = EMPLOYEE_BASIC_FIELDS.map { |column| employee_cleared(target, column) }
    <<~SQL
      CREATE OR REPLACE FUNCTION #{EMPLOYEE_SSN_BLANK_FUNCTION}(p_value text, p_unparsable_blank boolean)
      RETURNS boolean
      LANGUAGE plpgsql
      STABLE
      SET search_path = pg_catalog, pg_temp
      AS $$
      DECLARE
        v_value text := btrim(p_value, #{WHITESPACE});
      BEGIN
        IF nullif(v_value, '') IS NULL THEN
          RETURN true;
        END IF;
        IF NOT (v_value IS JSON OBJECT) THEN
          RETURN false;
        END IF;
        BEGIN
          RETURN COALESCE(v_value::jsonb ->> 'p' = '', false);
        EXCEPTION WHEN data_exception THEN
          RETURN p_unparsable_blank;
        END;
      END;
      $$;

      CREATE OR REPLACE FUNCTION #{EMPLOYEE_HOLD_FUNCTION}(p_employee_id bigint, p_company_id bigint)
      RETURNS TABLE (held boolean, until_on date)
      LANGUAGE sql
      STABLE
      SET search_path = pg_catalog, pg_temp
      AS $$
        WITH lines AS (
          SELECT l.project_id, l.workweek_started_on, l.pay_period_id
            FROM #{target}.#{LINE_TABLE} l
            WHERE l.company_id = p_company_id AND l.employee_id = p_employee_id AND l.project_id IS NOT NULL
        ), dates AS (
          SELECT r.retention_locked_until AS until_on
            FROM lines l
            JOIN #{target}.certified_payroll_reports r ON r.company_id = p_company_id AND r.project_id = l.project_id
              AND r.week_starting_on = l.workweek_started_on AND l.pay_period_id = ANY (r.source_pay_period_ids)
          UNION ALL
          SELECT #{target}.#{RETENTION_UNTIL}(pp.pay_date, p.prime_contract_completed_on)
            FROM lines l
            JOIN #{target}.pay_periods pp ON pp.id = l.pay_period_id AND pp.company_id = p_company_id
            LEFT JOIN #{target}.certified_payroll_projects p ON p.id = l.project_id AND p.company_id = p_company_id
            WHERE pp.committed_at IS NOT NULL OR pp.status = 'committed'
        ), kept AS (
          SELECT until_on FROM dates WHERE #{held('until_on')}
        )
        SELECT EXISTS (SELECT 1 FROM kept),
          CASE WHEN EXISTS (SELECT 1 FROM kept WHERE until_on IS NULL) THEN NULL ELSE (SELECT max(until_on) FROM kept) END
      $$;

      CREATE OR REPLACE FUNCTION #{EMPLOYEE_FUNCTION_NAME}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      DECLARE
        v_held boolean;
        v_until date;
      BEGIN
        IF TG_OP = 'UPDATE' AND NOT (#{cleared.join("
          OR ")}) THEN
          RETURN NEW;
        END IF;
        SELECT h.held, h.until_on INTO v_held, v_until FROM #{target}.#{EMPLOYEE_HOLD_FUNCTION}(OLD.id, OLD.company_id) h;
        IF v_held IS NOT TRUE THEN
          IF TG_OP = 'DELETE' THEN
            RETURN OLD;
          END IF;
          RETURN NEW;
        END IF;
        IF v_until IS NULL THEN
          RAISE EXCEPTION '#{EMPLOYEE_MESSAGE} while its project has no prime contract completion date (29 CFR 5.5(a)(3)); their name, SSN, address, phone and email can''t be deleted or cleared'
            USING ERRCODE = 'check_violation';
        END IF;
        RAISE EXCEPTION '#{EMPLOYEE_MESSAGE} until % (29 CFR 5.5(a)(3)); their name, SSN, address, phone and email can''t be deleted or cleared before then', v_until
          USING ERRCODE = 'check_violation';
      END;
      $$;

      DROP TRIGGER IF EXISTS #{EMPLOYEE_DELETE_TRIGGER} ON employees;
      CREATE TRIGGER #{EMPLOYEE_DELETE_TRIGGER}
        BEFORE DELETE ON employees
        FOR EACH ROW EXECUTE FUNCTION #{EMPLOYEE_FUNCTION_NAME}();

      DROP TRIGGER IF EXISTS #{EMPLOYEE_FIELDS_TRIGGER} ON employees;
      CREATE TRIGGER #{EMPLOYEE_FIELDS_TRIGGER}
        BEFORE UPDATE OF #{EMPLOYEE_BASIC_FIELDS.join(', ')} ON employees
        FOR EACH ROW EXECUTE FUNCTION #{EMPLOYEE_FUNCTION_NAME}();
    SQL
  end

  def self.drop_employee_sql
    <<~SQL
      DROP TRIGGER IF EXISTS #{EMPLOYEE_FIELDS_TRIGGER} ON employees;
      DROP TRIGGER IF EXISTS #{EMPLOYEE_DELETE_TRIGGER} ON employees;
      DROP FUNCTION IF EXISTS #{EMPLOYEE_FUNCTION_NAME}();
      DROP FUNCTION IF EXISTS #{EMPLOYEE_HOLD_FUNCTION}(bigint, bigint);
      DROP FUNCTION IF EXISTS #{EMPLOYEE_SSN_BLANK_FUNCTION}(text, boolean);
    SQL
  end

  # PR B's up: only the lock function (with the line branch) and the line
  # triggers, so it locks payroll_item_certified_lines and nothing else of PR A's.
  def self.line_schema_sql(schema)
    target = PG::Connection.quote_ident(schema)
    "#{enforce_function_sql(target, include_lines: true)}\n#{lock_triggers_sql(LINE_TABLE)}"
  end

  # PR B's down: the lock function without the line branch.
  def self.enforce_without_lines_sql(schema)
    enforce_function_sql(PG::Connection.quote_ident(schema), include_lines: false)
  end

  # Line triggers only (PR B's down); the function itself is reinstalled without the line branch.
  def self.drop_line_sql
    "DROP TRIGGER IF EXISTS #{truncate_trigger(LINE_TABLE)} ON #{LINE_TABLE};\nDROP TRIGGER IF EXISTS #{lock_trigger(LINE_TABLE)} ON #{LINE_TABLE};\n"
  end

  def self.drop_sql(include_lines: false)
    triggers = tables(include_lines: include_lines).flat_map do |table|
      [ "DROP TRIGGER IF EXISTS #{truncate_trigger(table)} ON #{table};", "DROP TRIGGER IF EXISTS #{lock_trigger(table)} ON #{table};" ]
    end
    <<~SQL
      #{triggers.join("\n")}
      DROP TRIGGER IF EXISTS #{PAY_PERIOD_TRIGGER} ON pay_periods;
      DROP TRIGGER IF EXISTS certified_payroll_projects_retention_cascade ON certified_payroll_projects;
      DROP TRIGGER IF EXISTS certified_payroll_projects_retention_date ON certified_payroll_projects;
      DROP TRIGGER IF EXISTS certified_payroll_reports_retention_refresh ON certified_payroll_reports;
      DROP TRIGGER IF EXISTS certified_payroll_reports_retention_date ON certified_payroll_reports;
      DROP FUNCTION IF EXISTS #{HELD_KEY_SIGNATURE};
      DROP FUNCTION IF EXISTS #{ENFORCE}();
      DROP FUNCTION IF EXISTS #{REFRESH_PAY_PERIOD_RETENTION}();
      DROP FUNCTION IF EXISTS #{CASCADE_PROJECT_RETENTION}();
      DROP FUNCTION IF EXISTS #{SET_PROJECT_RETENTION}();
      DROP FUNCTION IF EXISTS #{REFRESH_PROJECT_RETENTION}();
      DROP FUNCTION IF EXISTS #{SET_REPORT_RETENTION}();
      DROP FUNCTION IF EXISTS #{REPORT_CHAIN_UNTIL}(bigint, bigint);
      DROP FUNCTION IF EXISTS #{PROJECT_RETENTION_UNTIL}(bigint, bigint, date);
      DROP FUNCTION IF EXISTS #{REPORT_PAY_DATE}(bigint, bigint[], date);
      DROP FUNCTION IF EXISTS #{RETENTION_UNTIL}(date, date);
      DROP FUNCTION IF EXISTS #{YEARS_AFTER}(date, integer);
    SQL
  end
end
