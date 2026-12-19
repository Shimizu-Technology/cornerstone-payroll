# frozen_string_literal: true

require "pg"

# p3.11: database guards for the final-pay rehearsal tables. A rehearsal is a
# gated record of how a separated worker's final pay would be calculated,
# delivered and, if disputed, noticed and left open. It never moves money.
module FinalPayRehearsalGuards
  # Identity and calculation facts never change after the rehearsal is saved.
  IMMUTABLE_COLUMNS = %w[
    id company_id employee_id pay_period_id separation_kind separated_on last_worked_on notice_given_at
    rule_key ruleset_version citation deadline_on deadline_at earned_gross_cents calculation calculation_digest
    created_by_id created_at
  ].freeze
  # Evidence is set once. A recorded delivery, notice, claim or conceded
  # payment is never cleared, rewritten or silently zeroed.
  SET_ONCE_COLUMNS = %w[
    delivery_method delivered_at delivery_reference delivery_proof_reference delivery_recorded_by_id on_time
    total_claimed_cents conceded_amount_cents conceded_unconditional disputed_open_amount_cents disputed_at disputed_by_id
    worker_notice_recorded_at worker_notice_reference director_notice_recorded_at director_notice_reference
    conceded_delivery_method conceded_delivered_at conceded_delivery_reference conceded_proof_reference
    conceded_on_time conceded_recorded_by_id
    resolved_at resolved_by_id resolution_kind resolution_note resolution_reference
  ].freeze

  INSERT_FUNCTION_NAME = "guard_final_pay_rehearsal_insert"
  REAL_COMPANY_KEY = "timekeeping.final_pay_rehearsal"
  PHONE_CLOCK_KEY = "timekeeping.phone_clock"

  # What DatabaseIntegrity.verify! expects of the current insert guard, beyond
  # its body. canonical_schema is already quoted (quote_ident).
  def self.insert_function_attributes(canonical_schema = "public")
    {
      security_definer: false,
      config: [ "search_path=pg_catalog, #{canonical_schema}" ].freeze
    }.freeze
  end

  # allow_real_companies: false is the guard the tables were created with
  # (demo companies only); true is the current one (AP-8).
  def self.schema_sql(allow_real_companies: false, schema: "public")
    immutable = IMMUTABLE_COLUMNS.map { |column| "NEW.#{column} IS DISTINCT FROM OLD.#{column}" }.join("\n          OR ")
    set_once = SET_ONCE_COLUMNS.map do |column|
      "IF OLD.#{column} IS NOT NULL AND NEW.#{column} IS DISTINCT FROM OLD.#{column} THEN\n" \
        "          RAISE EXCEPTION 'Final pay rehearsal evidence (#{column}) is kept once recorded' USING ERRCODE = 'check_violation';\n" \
        "        END IF;"
    end.join("\n        ")

    <<~SQL
      CREATE OR REPLACE FUNCTION prevent_final_pay_rehearsal_event_mutation() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        RAISE EXCEPTION 'Final pay rehearsal events are append-only evidence'
          USING ERRCODE = 'check_violation';
      END;
      $$;

      #{insert_guard_sql(allow_real_companies: allow_real_companies, schema: schema)}

      CREATE OR REPLACE FUNCTION guard_final_pay_rehearsal_change() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF TG_OP = 'DELETE' OR TG_OP = 'TRUNCATE' THEN
          RAISE EXCEPTION 'Final pay rehearsals are kept as evidence'
            USING ERRCODE = 'check_violation';
        END IF;
        IF #{immutable} THEN
          RAISE EXCEPTION 'Final pay rehearsal calculation facts are kept as evidence'
            USING ERRCODE = 'check_violation';
        END IF;
        #{set_once}
        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS final_pay_rehearsals_demo_only ON timekeeping_final_pay_rehearsals;
      CREATE TRIGGER final_pay_rehearsals_demo_only
        BEFORE INSERT ON timekeeping_final_pay_rehearsals
        FOR EACH ROW EXECUTE FUNCTION guard_final_pay_rehearsal_insert();

      DROP TRIGGER IF EXISTS final_pay_rehearsals_keep_evidence ON timekeeping_final_pay_rehearsals;
      CREATE TRIGGER final_pay_rehearsals_keep_evidence
        BEFORE UPDATE OR DELETE ON timekeeping_final_pay_rehearsals
        FOR EACH ROW EXECUTE FUNCTION guard_final_pay_rehearsal_change();

      DROP TRIGGER IF EXISTS final_pay_rehearsals_no_truncate ON timekeeping_final_pay_rehearsals;
      CREATE TRIGGER final_pay_rehearsals_no_truncate
        BEFORE TRUNCATE ON timekeeping_final_pay_rehearsals
        FOR EACH STATEMENT EXECUTE FUNCTION guard_final_pay_rehearsal_change();

      DROP TRIGGER IF EXISTS final_pay_rehearsal_events_append_only ON timekeeping_final_pay_rehearsal_events;
      CREATE TRIGGER final_pay_rehearsal_events_append_only
        BEFORE UPDATE OR DELETE ON timekeeping_final_pay_rehearsal_events
        FOR EACH ROW EXECUTE FUNCTION prevent_final_pay_rehearsal_event_mutation();

      DROP TRIGGER IF EXISTS final_pay_rehearsal_events_no_truncate ON timekeeping_final_pay_rehearsal_events;
      CREATE TRIGGER final_pay_rehearsal_events_no_truncate
        BEFORE TRUNCATE ON timekeeping_final_pay_rehearsal_events
        FOR EACH STATEMENT EXECUTE FUNCTION prevent_final_pay_rehearsal_event_mutation();
    SQL
  end

  # The function behind the final_pay_rehearsals_demo_only trigger (the trigger
  # keeps its original name). It reads companies and company_module_switches as
  # the inserting session, so under row level security a row for a company the
  # session can't see is refused.
  #
  # schema: the schema the guarded tables live in. Both versions pin
  # search_path, so a session's temporary companies or company_module_switches
  # table is never read instead of the real one. The current guard also names
  # the schema on each table. The demo-only guard keeps its original body,
  # because the release before AP-8 compares it exactly in
  # DatabaseIntegrity.verify!, and lists pg_temp last instead: left out,
  # pg_temp would be searched first.
  def self.insert_guard_sql(allow_real_companies:, schema: "public")
    quoted_schema = PG::Connection.quote_ident(schema)
    return <<~SQL unless allow_real_companies
      CREATE OR REPLACE FUNCTION guard_final_pay_rehearsal_insert() RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, #{quoted_schema}, pg_temp
      AS $$
      BEGIN
        IF NOT EXISTS (SELECT 1 FROM companies WHERE id = NEW.company_id AND demo = true) THEN
          RAISE EXCEPTION 'Final pay can be rehearsed only for a demo company during Phase 3'
            USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
      END;
      $$;
    SQL

    <<~SQL
      CREATE OR REPLACE FUNCTION #{INSERT_FUNCTION_NAME}() RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, #{quoted_schema}
      AS $$
      BEGIN
        IF EXISTS (SELECT 1 FROM #{quoted_schema}.companies WHERE id = NEW.company_id AND demo = true) THEN
          RETURN NEW;
        END IF;
        -- A real company: active, live payroll (a practice copy or legacy demo is
        -- 'migration_rehearsal'), and both switches open. An open Phone clock row
        -- counts only with its go-live readiness results, the same rule as
        -- CompanyModuleSwitch.phone_clock_go_live_ready, so a row written before
        -- general availability can't open this guard. Whether a row made for the
        -- isolated rehearsal still counts depends on the deployment, which only
        -- ModuleSwitch.inert_activation? can tell.
        IF EXISTS (
          SELECT 1 FROM #{quoted_schema}.companies
          WHERE id = NEW.company_id AND demo = false AND active = true AND payroll_environment = 'live'
        ) AND EXISTS (
          SELECT 1 FROM #{quoted_schema}.company_module_switches
          WHERE company_id = NEW.company_id AND key = '#{REAL_COMPANY_KEY}' AND turned_off_at IS NULL
        ) AND EXISTS (
          SELECT 1 FROM #{quoted_schema}.company_module_switches phone_clock
          WHERE phone_clock.company_id = NEW.company_id AND phone_clock.key = '#{PHONE_CLOCK_KEY}'
            AND phone_clock.turned_off_at IS NULL
            AND CASE WHEN jsonb_typeof(phone_clock.checks) = 'array' THEN (
              SELECT COUNT(DISTINCT readiness.value ->> 'key')
              FROM jsonb_array_elements(phone_clock.checks) AS readiness(value)
              WHERE jsonb_typeof(readiness.value) = 'object'
                AND jsonb_typeof(readiness.value -> 'key') = 'string'
                AND readiness.value ->> 'key' IN ('workweek_and_breaks', 'walkthrough')
                AND jsonb_typeof(readiness.value -> 'result') = 'string'
                AND btrim(readiness.value ->> 'result', E' \\t\\n\\r\\f\\x0B') <> ''
            ) ELSE 0 END = 2
        ) THEN
          RETURN NEW;
        END IF;
        RAISE EXCEPTION 'Final pay can be rehearsed only for a demo company, or an active live company with Phone clock and Final pay rehearsal on'
          USING ERRCODE = 'check_violation';
      END;
      $$;
    SQL
  end
end
