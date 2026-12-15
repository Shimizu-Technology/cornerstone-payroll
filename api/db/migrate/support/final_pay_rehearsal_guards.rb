# frozen_string_literal: true

# p3.11: database guards for the final-pay rehearsal tables. A rehearsal is a
# dark-gated record of how a separated worker's final pay would be calculated,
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

  def self.schema_sql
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

      CREATE OR REPLACE FUNCTION guard_final_pay_rehearsal_insert() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF NOT EXISTS (SELECT 1 FROM companies WHERE id = NEW.company_id AND demo = true) THEN
          RAISE EXCEPTION 'Final pay can be rehearsed only for a demo company during Phase 3'
            USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
      END;
      $$;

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
end
