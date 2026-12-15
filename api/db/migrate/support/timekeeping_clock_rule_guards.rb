# frozen_string_literal: true

# Retention guards for a company's clock rules and the history of mid-shift
# work category switches (p3.02, #875). Installed by the migration and
# re-installed on every schema load through DatabaseIntegrity.snapshot_sql.
module TimekeepingClockRuleGuards
  TABLES = %w[
    timekeeping_clock_rules
    timekeeping_work_category_switches
  ].freeze

  def self.schema_sql
    <<~SQL
      CREATE OR REPLACE FUNCTION protect_timekeeping_clock_rules() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
          RAISE EXCEPTION 'Timekeeping clock rules are retained; switch each rule off instead'
            USING ERRCODE = 'check_violation';
        END IF;

        IF (NEW.id, NEW.company_id, NEW.created_at) IS DISTINCT FROM (OLD.id, OLD.company_id, OLD.created_at) THEN
          RAISE EXCEPTION 'A company''s clock rules row cannot move to another company'
            USING ERRCODE = 'check_violation';
        END IF;

        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_clock_rules_retained ON timekeeping_clock_rules;
      CREATE TRIGGER timekeeping_clock_rules_retained
        BEFORE UPDATE OR DELETE ON timekeeping_clock_rules
        FOR EACH ROW EXECUTE FUNCTION protect_timekeeping_clock_rules();

      DROP TRIGGER IF EXISTS timekeeping_clock_rules_no_truncate ON timekeeping_clock_rules;
      CREATE TRIGGER timekeeping_clock_rules_no_truncate
        BEFORE TRUNCATE ON timekeeping_clock_rules
        FOR EACH STATEMENT EXECUTE FUNCTION protect_timekeeping_clock_rules();

      CREATE OR REPLACE FUNCTION prevent_timekeeping_work_category_switch_mutation() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        RAISE EXCEPTION 'Work category switches are append-only and cannot be modified or deleted'
          USING ERRCODE = 'check_violation';
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_work_category_switches_append_only ON timekeeping_work_category_switches;
      CREATE TRIGGER timekeeping_work_category_switches_append_only
        BEFORE UPDATE OR DELETE ON timekeeping_work_category_switches
        FOR EACH ROW EXECUTE FUNCTION prevent_timekeeping_work_category_switch_mutation();

      DROP TRIGGER IF EXISTS timekeeping_work_category_switches_no_truncate ON timekeeping_work_category_switches;
      CREATE TRIGGER timekeeping_work_category_switches_no_truncate
        BEFORE TRUNCATE ON timekeeping_work_category_switches
        FOR EACH STATEMENT EXECUTE FUNCTION prevent_timekeeping_work_category_switch_mutation();

      CREATE OR REPLACE FUNCTION guard_timekeeping_work_category_switch_insert() RETURNS trigger
      LANGUAGE plpgsql AS $$
      DECLARE
        shift_status text;
        shift_in timestamp;
        latest_switch timestamp;
      BEGIN
        SELECT status, clocked_in_at INTO shift_status, shift_in
          FROM timekeeping_shifts
         WHERE id = NEW.shift_id
           AND company_id = NEW.company_id
           AND clock_subject_id = NEW.clock_subject_id
         FOR SHARE;

        IF shift_status IS DISTINCT FROM 'working' OR NEW.switched_at <= shift_in THEN
          RAISE EXCEPTION 'A work category switch must fall inside a shift that is still open and working'
            USING ERRCODE = 'check_violation';
        END IF;

        SELECT max(switched_at) INTO latest_switch
          FROM timekeeping_work_category_switches
         WHERE company_id = NEW.company_id
           AND shift_id = NEW.shift_id;

        IF latest_switch IS NOT NULL AND NEW.switched_at <= latest_switch THEN
          RAISE EXCEPTION 'A work category switch must come after the shift''s previous switch'
            USING ERRCODE = 'check_violation';
        END IF;

        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_work_category_switches_insert_guard ON timekeeping_work_category_switches;
      CREATE TRIGGER timekeeping_work_category_switches_insert_guard
        BEFORE INSERT ON timekeeping_work_category_switches
        FOR EACH ROW EXECUTE FUNCTION guard_timekeeping_work_category_switch_insert();
    SQL
  end
end
