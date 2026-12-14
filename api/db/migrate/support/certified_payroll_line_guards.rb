# frozen_string_literal: true

require "pg"

# Certified payroll CP-1.3a (docs/certified-payroll/CALCULATION_DESIGN.md §1.4,
# §3.1-§3.3).
#
# payroll_item_certified_lines is the frozen output of a certified calculation.
# A BEFORE trigger derives the project regime, wage determination and rate id
# arrays from regime_floors, so the application can't store arrays that
# disagree with the floors the setup guards read. Lines change only while
# their run is a draft or calculated run that was never committed (the same
# rule as payroll_item_loan_schedule_lines); approve freezes them.
#
# A line is frozen when its run is approved or committed. Wage determination
# rates, revisions and regime layers named by a frozen line can't change or be
# removed, except a revision's one close (ends_on NULL to a date no frozen line
# works after) and its source document. Each guard locks the frozen lines'
# runs FOR SHARE in id order before checking them.
#
# payroll_items.certified_calculated_at is the certified-calculated marker.
# While it is set and the run is uncommitted, the paycheck's worked hours
# (scalar regular and overtime, and the regular and overtime parts of its
# rate buckets) change only inside the calculator's per-paycheck permission,
# and the marker clears only through CertifiedPayroll::ResetPay's one audited
# transition. On a committed run neither can change.
module CertifiedPayrollLineGuards
  LINE_TABLE = "payroll_item_certified_lines"
  TRIGGER_FUNCTION_ATTRIBUTES = { security_definer: false, config: [ "search_path=pg_catalog, pg_temp" ] }.freeze
  FUNCTION_NAMES = %w[
    derive_payroll_item_certified_line_ids
    protect_payroll_item_certified_lines
    protect_certified_payroll_frozen_wd_rates
    protect_certified_payroll_frozen_wage_determinations
    protect_certified_payroll_frozen_project_regimes
    certified_payroll_item_worked_hours
    protect_certified_payroll_item_hours
  ].freeze
  # The GUC the calculator sets to the one paycheck id it may write.
  CALCULATION_SETTING = "cornerstone.certified_calculation_item"
  RESET_ACTION = "certified_payroll#reset_pay"
  WD_DOCUMENT_COLUMNS = %w[
    source_document_storage_key source_document_filename source_document_content_type source_document_byte_size
    source_document_sha256 source_document_uploaded_at source_document_uploaded_by_user_id
  ].freeze

  def self.schema_sql(schema)
    target = PG::Connection.quote_ident(schema)
    frozen_run = "(pp.status NOT IN ('draft', 'calculated') OR pp.committed_at IS NOT NULL)"
    document_columns = WD_DOCUMENT_COLUMNS.map { |column| "'#{column}'" }.join(" - ")
    <<~SQL
      CREATE OR REPLACE FUNCTION derive_payroll_item_certified_line_ids()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      BEGIN
        -- Before the CHECK constraints run, so a scalar or object gets this message.
        IF jsonb_typeof(NEW.regime_floors) IS DISTINCT FROM 'array' THEN
          RAISE EXCEPTION 'certified_lines_regime_floors: regime_floors must be an array'
            USING ERRCODE = 'check_violation';
        END IF;
        NEW.project_regime_ids := ARRAY(
          SELECT DISTINCT (floor ->> 'project_regime_id')::bigint FROM jsonb_array_elements(NEW.regime_floors) floor
          WHERE nullif(floor ->> 'project_regime_id', '') IS NOT NULL ORDER BY 1);
        NEW.wage_determination_ids := ARRAY(
          SELECT DISTINCT (floor ->> 'wage_determination_id')::bigint FROM jsonb_array_elements(NEW.regime_floors) floor
          WHERE nullif(floor ->> 'wage_determination_id', '') IS NOT NULL ORDER BY 1);
        NEW.wd_rate_ids := ARRAY(
          SELECT DISTINCT (floor ->> 'wd_rate_id')::bigint FROM jsonb_array_elements(NEW.regime_floors) floor
          WHERE nullif(floor ->> 'wd_rate_id', '') IS NOT NULL ORDER BY 1);
        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS payroll_item_certified_lines_derive_ids ON #{LINE_TABLE};
      CREATE TRIGGER payroll_item_certified_lines_derive_ids
        BEFORE INSERT OR UPDATE ON #{LINE_TABLE}
        FOR EACH ROW EXECUTE FUNCTION derive_payroll_item_certified_line_ids();

      CREATE OR REPLACE FUNCTION protect_payroll_item_certified_lines()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      DECLARE
        v_run record;
      BEGIN
        IF TG_OP = 'TRUNCATE' THEN
          RAISE EXCEPTION 'payroll_item_certified_lines can''t be truncated'
            USING ERRCODE = 'check_violation';
        END IF;

        FOR v_run IN
          SELECT status, committed_at FROM #{target}.pay_periods
            WHERE (TG_OP <> 'INSERT' AND id = OLD.pay_period_id AND company_id = OLD.company_id)
              OR (TG_OP <> 'DELETE' AND id = NEW.pay_period_id AND company_id = NEW.company_id)
            ORDER BY id
            FOR SHARE
        LOOP
          IF v_run.status NOT IN ('draft', 'calculated') OR v_run.committed_at IS NOT NULL THEN
            RAISE EXCEPTION 'certified_lines_frozen: certified lines change only on a draft or calculated payroll; invalidate the approval first'
              USING ERRCODE = 'check_violation';
          END IF;
        END LOOP;

        IF TG_OP = 'DELETE' THEN
          RETURN OLD;
        END IF;
        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS payroll_item_certified_lines_freeze ON #{LINE_TABLE};
      CREATE TRIGGER payroll_item_certified_lines_freeze
        BEFORE INSERT OR UPDATE OR DELETE ON #{LINE_TABLE}
        FOR EACH ROW EXECUTE FUNCTION protect_payroll_item_certified_lines();

      DROP TRIGGER IF EXISTS payroll_item_certified_lines_no_truncate ON #{LINE_TABLE};
      CREATE TRIGGER payroll_item_certified_lines_no_truncate
        BEFORE TRUNCATE ON #{LINE_TABLE}
        FOR EACH STATEMENT EXECUTE FUNCTION protect_payroll_item_certified_lines();

      CREATE OR REPLACE FUNCTION protect_certified_payroll_frozen_wd_rates()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      BEGIN
        IF TG_OP = 'UPDATE' AND (NEW.basic_hourly_rate, NEW.fringe_hourly_rate, NEW.is_conformance)
          IS NOT DISTINCT FROM (OLD.basic_hourly_rate, OLD.fringe_hourly_rate, OLD.is_conformance) THEN
          RETURN NEW;
        END IF;
        PERFORM 1 FROM #{target}.pay_periods pp
          WHERE pp.id IN (SELECT l.pay_period_id FROM #{target}.#{LINE_TABLE} l WHERE OLD.id = ANY (l.wd_rate_ids))
          ORDER BY pp.id FOR SHARE;
        IF EXISTS (
          SELECT 1 FROM #{target}.#{LINE_TABLE} l JOIN #{target}.pay_periods pp ON pp.id = l.pay_period_id
          WHERE OLD.id = ANY (l.wd_rate_ids) AND #{frozen_run}
        ) THEN
          RAISE EXCEPTION 'certified_rate_frozen: this rate was used on an approved payroll and can''t be changed'
            USING ERRCODE = 'check_violation';
        END IF;
        IF TG_OP = 'DELETE' THEN
          RETURN OLD;
        END IF;
        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS certified_payroll_wd_rates_frozen ON certified_payroll_wd_rates;
      CREATE TRIGGER certified_payroll_wd_rates_frozen
        BEFORE UPDATE OR DELETE ON certified_payroll_wd_rates
        FOR EACH ROW EXECUTE FUNCTION protect_certified_payroll_frozen_wd_rates();

      CREATE OR REPLACE FUNCTION protect_certified_payroll_frozen_wage_determinations()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      DECLARE
        v_new jsonb := to_jsonb(NEW) - 'updated_at' - #{document_columns};
        v_old jsonb := to_jsonb(OLD) - 'updated_at' - #{document_columns};
      BEGIN
        IF OLD.ends_on IS NULL AND NEW.ends_on IS NOT NULL THEN
          v_new := v_new - 'ends_on';
          v_old := v_old - 'ends_on';
        END IF;
        IF v_new = v_old AND NOT (OLD.ends_on IS NULL AND NEW.ends_on IS NOT NULL) THEN
          RETURN NEW;
        END IF;
        PERFORM 1 FROM #{target}.pay_periods pp
          WHERE pp.id IN (SELECT l.pay_period_id FROM #{target}.#{LINE_TABLE} l WHERE OLD.id = ANY (l.wage_determination_ids))
          ORDER BY pp.id FOR SHARE;
        IF v_new <> v_old AND EXISTS (
          SELECT 1 FROM #{target}.#{LINE_TABLE} l JOIN #{target}.pay_periods pp ON pp.id = l.pay_period_id
          WHERE OLD.id = ANY (l.wage_determination_ids) AND #{frozen_run}
        ) THEN
          RAISE EXCEPTION 'certified_wd_frozen: this wage determination was used on an approved payroll; only its end date and document can change'
            USING ERRCODE = 'check_violation';
        END IF;
        IF OLD.ends_on IS NULL AND NEW.ends_on IS NOT NULL AND EXISTS (
          SELECT 1 FROM #{target}.#{LINE_TABLE} l JOIN #{target}.pay_periods pp ON pp.id = l.pay_period_id
          WHERE OLD.id = ANY (l.wage_determination_ids) AND #{frozen_run} AND l.work_date > NEW.ends_on
        ) THEN
          RAISE EXCEPTION 'certified_wd_frozen: an approved payroll paid work under this wage determination after that end date'
            USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS certified_payroll_wage_determinations_frozen ON certified_payroll_wage_determinations;
      CREATE TRIGGER certified_payroll_wage_determinations_frozen
        BEFORE UPDATE ON certified_payroll_wage_determinations
        FOR EACH ROW EXECUTE FUNCTION protect_certified_payroll_frozen_wage_determinations();

      CREATE OR REPLACE FUNCTION protect_certified_payroll_frozen_project_regimes()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      BEGIN
        IF TG_OP = 'UPDATE' AND NEW.effective_on IS NOT DISTINCT FROM OLD.effective_on
          AND NEW.ends_on IS NOT DISTINCT FROM OLD.ends_on THEN
          RETURN NEW;
        END IF;
        PERFORM 1 FROM #{target}.pay_periods pp
          WHERE pp.id IN (SELECT l.pay_period_id FROM #{target}.#{LINE_TABLE} l WHERE OLD.id = ANY (l.project_regime_ids))
          ORDER BY pp.id FOR SHARE;
        IF TG_OP = 'DELETE' THEN
          IF EXISTS (
            SELECT 1 FROM #{target}.#{LINE_TABLE} l JOIN #{target}.pay_periods pp ON pp.id = l.pay_period_id
            WHERE OLD.id = ANY (l.project_regime_ids) AND #{frozen_run}
          ) THEN
            RAISE EXCEPTION 'certified_layer_frozen: this layer was used on an approved payroll, so it can''t be removed'
              USING ERRCODE = 'check_violation';
          END IF;
          RETURN OLD;
        END IF;
        IF EXISTS (
          SELECT 1 FROM #{target}.#{LINE_TABLE} l JOIN #{target}.pay_periods pp ON pp.id = l.pay_period_id
          WHERE OLD.id = ANY (l.project_regime_ids) AND #{frozen_run}
            AND (l.work_date < NEW.effective_on OR (NEW.ends_on IS NOT NULL AND l.work_date > NEW.ends_on))
        ) THEN
          RAISE EXCEPTION 'certified_layer_frozen: an approved payroll paid work under this layer outside those dates'
            USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS certified_payroll_project_regimes_frozen ON certified_payroll_project_regimes;
      CREATE TRIGGER certified_payroll_project_regimes_frozen
        BEFORE UPDATE OR DELETE ON certified_payroll_project_regimes
        FOR EACH ROW EXECUTE FUNCTION protect_certified_payroll_frozen_project_regimes();

      -- The worked part of a paycheck: scalar regular and overtime hours, then
      -- each rate bucket with worked hours, by identity (wage rate id, else
      -- source bucket key, else label), in identity order. Holiday and PTO
      -- hours aren't part of it.
      CREATE OR REPLACE FUNCTION certified_payroll_item_worked_hours(p_hours numeric, p_overtime numeric, p_custom jsonb)
      RETURNS text[]
      LANGUAGE sql
      IMMUTABLE
      SET search_path = pg_catalog, pg_temp
      AS $$
        SELECT ARRAY[coalesce(p_hours, 0)::numeric(20, 6)::text, coalesce(p_overtime, 0)::numeric(20, 6)::text] || coalesce((
          SELECT array_agg(bucket.identity || '|' || bucket.regular::text || '|' || bucket.overtime::text ORDER BY bucket.identity, bucket.regular, bucket.overtime)
          FROM (
            SELECT coalesce(nullif(item ->> 'employee_wage_rate_id', ''), nullif(item ->> 'source_bucket_key', ''), item ->> 'label', '') AS identity,
              coalesce(nullif(item ->> 'regular_hours', '')::numeric, 0)::numeric(20, 6) AS regular,
              coalesce(nullif(item ->> 'overtime_hours', '')::numeric, 0)::numeric(20, 6) AS overtime
            FROM jsonb_array_elements(
              CASE WHEN jsonb_typeof(p_custom -> 'wage_rate_hours') = 'array' THEN p_custom -> 'wage_rate_hours' ELSE '[]'::jsonb END
            ) item
            WHERE jsonb_typeof(item) = 'object'
          ) bucket
          WHERE bucket.regular <> 0 OR bucket.overtime <> 0
        ), ARRAY[]::text[]);
      $$;

      CREATE OR REPLACE FUNCTION protect_certified_payroll_item_hours()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      DECLARE
        v_status text;
        v_committed_at timestamp;
        v_uncommitted boolean;
        v_permitted boolean;
        v_current_xid xid8;
        v_audit_xmin xid;
        v_age_delta bigint;
        v_audited boolean := false;
      BEGIN
        -- A certified paycheck keeps its run and owner, so it can't be moved off
        -- a committed run onto an editable one (review round 1, Gemini 3).
        IF (NEW.id, NEW.company_id, NEW.pay_period_id, NEW.employee_id)
          IS DISTINCT FROM (OLD.id, OLD.company_id, OLD.pay_period_id, OLD.employee_id) THEN
          RAISE EXCEPTION 'certified_pay_marker: a certified paycheck keeps its payroll run and employee'
            USING ERRCODE = 'check_violation';
        END IF;
        SELECT status, committed_at INTO v_status, v_committed_at
          FROM #{target}.pay_periods WHERE id = OLD.pay_period_id FOR SHARE;
        v_uncommitted := coalesce(v_status IN ('draft', 'calculated'), false) AND v_committed_at IS NULL;
        v_permitted := current_setting('#{CALCULATION_SETTING}', true) IS NOT DISTINCT FROM NEW.id::text;

        IF NEW.certified_calculated_at IS NULL THEN
          IF NOT v_uncommitted THEN
            RAISE EXCEPTION 'certified_pay_marker: certified pay on a committed payroll can''t be reset'
              USING ERRCODE = 'check_violation';
          END IF;
          IF NEW.certified_calculated_switch_id IS NOT NULL
            OR coalesce(NEW.hours_worked, 0) <> 0 OR coalesce(NEW.overtime_hours, 0) <> 0
            OR coalesce(NEW.gross_pay, 0) <> 0
            OR cardinality(#{target}.certified_payroll_item_worked_hours(NULL, NULL, NEW.custom_columns_data)) > 2
            OR coalesce(NEW.calculation_context_snapshot ? 'certified_payroll', false)
            OR EXISTS (SELECT 1 FROM #{target}.payroll_item_earnings WHERE payroll_item_id = NEW.id)
            OR EXISTS (SELECT 1 FROM #{target}.#{LINE_TABLE} WHERE payroll_item_id = NEW.id) THEN
            RAISE EXCEPTION 'certified_pay_marker: reset certified pay leaves no hours, pay, earning rows, certified lines or certified record'
              USING ERRCODE = 'check_violation';
          END IF;
          v_current_xid := pg_current_xact_id();
          FOR v_audit_xmin IN
            SELECT xmin FROM #{target}.audit_logs
              WHERE record_type = 'PayrollItem' AND record_id = NEW.id AND action = '#{RESET_ACTION}'
          LOOP
            IF v_audit_xmin = v_current_xid::xid THEN
              v_audited := true;
            ELSE
              -- A row written in a savepoint carries its subtransaction's xid.
              v_age_delta := age(v_audit_xmin)::bigint - age(v_current_xid::xid)::bigint;
              IF v_age_delta <= 0
                AND pg_xact_status(((v_current_xid::text::bigint - v_age_delta)::text)::xid8) = 'in progress' THEN
                v_audited := true;
              END IF;
            END IF;
            EXIT WHEN v_audited;
          END LOOP;
          IF NOT v_audited THEN
            RAISE EXCEPTION 'certified_pay_marker: certified pay is reset only with an audit record in the same transaction'
              USING ERRCODE = 'check_violation';
          END IF;
          RETURN NEW;
        END IF;

        IF (NEW.certified_calculated_at, NEW.certified_calculated_switch_id)
            IS NOT DISTINCT FROM (OLD.certified_calculated_at, OLD.certified_calculated_switch_id)
          AND #{target}.certified_payroll_item_worked_hours(NEW.hours_worked, NEW.overtime_hours, NEW.custom_columns_data)
            = #{target}.certified_payroll_item_worked_hours(OLD.hours_worked, OLD.overtime_hours, OLD.custom_columns_data) THEN
          RETURN NEW;
        END IF;
        IF v_uncommitted AND v_permitted THEN
          RETURN NEW;
        END IF;
        RAISE EXCEPTION 'certified_pay_marker: regular and overtime hours on a certified paycheck come from certified hours; reset certified pay to change them'
          USING ERRCODE = 'check_violation';
      END;
      $$;

      -- The WHEN clause is written as pg_get_triggerdef prints it, so DatabaseIntegrity.verify! matches.
      DROP TRIGGER IF EXISTS payroll_items_certified_hours ON payroll_items;
      CREATE TRIGGER payroll_items_certified_hours
        BEFORE UPDATE ON payroll_items
        FOR EACH ROW WHEN ((old.certified_calculated_at IS NOT NULL))
        EXECUTE FUNCTION protect_certified_payroll_item_hours();
    SQL
  end

  def self.drop_sql
    <<~SQL
      DROP TRIGGER IF EXISTS payroll_items_certified_hours ON payroll_items;
      DROP TRIGGER IF EXISTS certified_payroll_project_regimes_frozen ON certified_payroll_project_regimes;
      DROP TRIGGER IF EXISTS certified_payroll_wage_determinations_frozen ON certified_payroll_wage_determinations;
      DROP TRIGGER IF EXISTS certified_payroll_wd_rates_frozen ON certified_payroll_wd_rates;
      #{FUNCTION_NAMES.reverse.map { |name| name == 'certified_payroll_item_worked_hours' ? "DROP FUNCTION IF EXISTS #{name}(numeric, numeric, jsonb);" : "DROP FUNCTION IF EXISTS #{name}();" }.join("\n")}
    SQL
  end
end
