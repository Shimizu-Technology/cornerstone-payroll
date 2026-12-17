# frozen_string_literal: true

# Positive non-clearing proof for a legacy AIRE paper check retired while the
# prior timekeeping service is detached (p5.04, #901).
#
# check_non_clearing_proofs is strictly append-only evidence. The insert guard
# re-checks, against the rows themselves, what the application checks under
# its locks:
# - confirmed_on is not after today's Guam business date, for every kind;
# - normalized_check_number is the identity of original_check_number, the way
#   CheckNumberIdentity.normalize takes it;
# - the paycheck belongs to the company and pay period, its net pay is exactly
#   original_amount_cents, and the confirming user is in the company's
#   organization;
# - the check never cleared: the newest cleared or clearing_reversed event for
#   the paycheck and check number (by identity) is not "cleared";
# - a retirement names the paycheck's current check number, and a Positive Pay
#   void with payer destruction names a check never delivered;
# - a stop-payment renewal is a bank stop payment that extends the current
#   tip of an earlier proof of the same instrument (never one already
#   renewed) and carries an expiry;
# - a stale-dated proof is confirmed at least 180 days after the check date.
# Row-level (UPDATE, DELETE) and statement-level (TRUNCATE) triggers refuse
# every change after insert.
#
# It also extends the check reconciliation insert guard
# (validate_check_reconciliation_event_insert, db/integrity.sql) so the bank
# clearing of a check a detached reissue retired can be recorded, under that
# check's own number and amount as its reissue proof names them. Every other
# reconciliation is checked exactly as before.
module CheckNonClearingProofGuards
  TABLE = "check_non_clearing_proofs"
  FUNCTION_NAMES = %w[
    check_non_clearing_proof_identity guard_check_non_clearing_proof_insert protect_check_non_clearing_proofs
  ].freeze

  # Runs before any destructive step of a rollback, so a database holding
  # proof keeps its schema and only application code rolls back. Expects the
  # caller's lock_timeout and app.rls_mode = 'system'.
  def self.refuse_retained_evidence!(connection)
    return unless connection.table_exists?(TABLE)

    connection.execute("LOCK TABLE #{TABLE} IN ACCESS EXCLUSIVE MODE")
    return unless connection.select_value("SELECT EXISTS (SELECT 1 FROM #{TABLE})")

    raise ActiveRecord::IrreversibleMigration,
      "Check non-clearing proof must be retained. Roll back application code instead."
  end

  RECONCILIATION_FUNCTION = /CREATE OR REPLACE FUNCTION validate_check_reconciliation_event_insert\(\).*?\$\$ LANGUAGE plpgsql;/m
  RECONCILIATION_DECLARE_ANCHOR = "  latest_effective_on date;\n"
  RECONCILIATION_NUMBER_ANCHOR = "  IF coalesce(btrim(source_number, blank_space), '') = '' OR NEW.check_number IS DISTINCT FROM source_number THEN\n"
  RECONCILIATION_TRANSITION_ANCHOR = "  IF NEW.event_type = 'clearing_reversed' THEN\n"
  RETIRED_INSTRUMENT_SQL = <<~SQL.indent(2)
    -- p5.04: a check a detached reissue retired is reconciled under the
    -- number and amount its reissue proof names, only to record or reverse
    -- the bank's clearing of it.
    IF NEW.payroll_item_id IS NOT NULL AND NEW.check_number IS DISTINCT FROM source_number THEN
      SELECT p.original_check_number, p.original_amount_cents INTO retired_number, retired_amount_cents
      FROM check_non_clearing_proofs p
      WHERE p.company_id = NEW.company_id AND p.payroll_item_id = NEW.payroll_item_id
        AND p.operation_kind = 'detached_check_reissue' AND p.original_check_number = NEW.check_number
      ORDER BY p.id DESC
      LIMIT 1;
      IF retired_number IS NOT NULL THEN
        IF NEW.event_type NOT IN ('cleared', 'clearing_reversed') THEN
          RAISE EXCEPTION 'a retired check can only have its bank clearing recorded or reversed' USING ERRCODE = 'check_violation';
        END IF;
        source_number := retired_number;
        source_amount := retired_amount_cents::numeric / 100;
        source_voided := false;
      END IF;
    END IF;
  SQL
  # Whatever the retired check was before (prepared only, or marked for
  # replacement), only its own clearing history decides.
  RETIRED_TRANSITION_SQL = <<~SQL.indent(2)
    -- p5.04: a retired check, prepared only or marked for replacement
    -- before it was reissued, takes the bank's clearing all the same; only
    -- its own clearing history decides.
    IF retired_number IS NOT NULL THEN
      source_issued := true;
      SELECT e.event_type, e.effective_on INTO latest_event_type, latest_effective_on
      FROM check_reconciliation_events e
      WHERE e.payroll_item_id = NEW.payroll_item_id AND e.check_number = source_number
        AND e.event_type IN ('cleared', 'clearing_reversed')
      ORDER BY e.created_at DESC, e.id DESC
      LIMIT 1;
    END IF;
  SQL

  # The check reconciliation insert guard, as db/integrity.sql defines it,
  # with (retired_instruments: true) or without the retired-check branch.
  def self.reconciliation_guard_sql(retired_instruments: true)
    original = File.read(File.expand_path("../../integrity.sql", __dir__))[RECONCILIATION_FUNCTION]
    anchors = [ RECONCILIATION_DECLARE_ANCHOR, RECONCILIATION_NUMBER_ANCHOR, RECONCILIATION_TRANSITION_ANCHOR ]
    unless original && anchors.all? { |anchor| original.scan(anchor).one? }
      raise "The check reconciliation insert guard changed; review the retired-check branch"
    end
    return original unless retired_instruments

    original.sub(RECONCILIATION_DECLARE_ANCHOR, "#{RECONCILIATION_DECLARE_ANCHOR}  retired_number text;\n  retired_amount_cents bigint;\n")
      .sub(RECONCILIATION_NUMBER_ANCHOR, "#{RETIRED_INSTRUMENT_SQL}#{RECONCILIATION_NUMBER_ANCHOR}")
      .sub(RECONCILIATION_TRANSITION_ANCHOR, "#{RETIRED_TRANSITION_SQL}#{RECONCILIATION_TRANSITION_ANCHOR}")
  end

  def self.schema_sql
    proof_guards_sql + "\n" + reconciliation_guard_sql + "\n"
  end

  def self.proof_guards_sql
    <<~SQL
      CREATE OR REPLACE FUNCTION check_non_clearing_proof_identity(value text) RETURNS text
      LANGUAGE sql IMMUTABLE AS $$
        SELECT CASE
          WHEN trimmed = '' THEN NULL
          WHEN trimmed ~ '^[0-9]+$' THEN coalesce(nullif(ltrim(trimmed, '0'), ''), '0')
          ELSE trimmed
        END
        FROM (SELECT btrim(value, ' ' || chr(9) || chr(10) || chr(11) || chr(12) || chr(13)) AS trimmed) AS normalized
      $$;

      CREATE OR REPLACE FUNCTION guard_check_non_clearing_proof_insert() RETURNS trigger
      LANGUAGE plpgsql AS $$
      DECLARE
        guam_today date := (now() AT TIME ZONE 'Pacific/Guam')::date;
        item_period_id bigint;
        item_check_number text;
        item_net_pay numeric;
        item_issue_date date;
        latest_clearing text;
        prior check_non_clearing_proofs%ROWTYPE;
      BEGIN
        IF NEW.confirmed_on IS NULL OR NOT isfinite(NEW.confirmed_on) OR NEW.confirmed_on > guam_today THEN
          RAISE EXCEPTION 'Non-clearing proof cannot be confirmed after today''s Guam business date'
            USING ERRCODE = 'check_violation';
        END IF;
        IF NEW.normalized_check_number IS DISTINCT FROM check_non_clearing_proof_identity(NEW.original_check_number) THEN
          RAISE EXCEPTION 'Normalized check number must be the identity of the original check number'
            USING ERRCODE = 'check_violation';
        END IF;

        SELECT p.pay_period_id, p.check_number, p.net_pay, coalesce(p.check_date, pp.pay_date)
        INTO item_period_id, item_check_number, item_net_pay, item_issue_date
        FROM payroll_items p
        JOIN pay_periods pp ON pp.id = p.pay_period_id
        WHERE p.id = NEW.payroll_item_id AND p.company_id = NEW.company_id
        FOR SHARE OF p;
        IF NOT FOUND OR item_period_id IS DISTINCT FROM NEW.pay_period_id THEN
          RAISE EXCEPTION 'Paycheck must belong to the company and pay period' USING ERRCODE = 'check_violation';
        END IF;
        IF item_net_pay IS NULL OR item_net_pay * 100 <> round(item_net_pay * 100)
            OR NEW.original_amount_cents IS DISTINCT FROM round(item_net_pay * 100)::bigint THEN
          RAISE EXCEPTION 'Original amount must be the paycheck''s exact net pay in cents' USING ERRCODE = 'check_violation';
        END IF;
        IF NOT EXISTS (
          SELECT 1 FROM companies c
          JOIN users u ON u.organization_id = c.organization_id
          WHERE c.id = NEW.company_id AND u.id = NEW.confirmed_by_user_id
        ) THEN
          RAISE EXCEPTION 'Confirming user must belong to the company organization' USING ERRCODE = 'check_violation';
        END IF;

        SELECT e.event_type INTO latest_clearing
        FROM check_reconciliation_events e
        WHERE e.company_id = NEW.company_id AND e.payroll_item_id = NEW.payroll_item_id
          AND e.event_type IN ('cleared', 'clearing_reversed')
          AND check_non_clearing_proof_identity(e.check_number) = NEW.normalized_check_number
        ORDER BY e.created_at DESC, e.id DESC
        LIMIT 1;
        IF latest_clearing = 'cleared' THEN
          RAISE EXCEPTION 'The original check already cleared' USING ERRCODE = 'check_violation';
        END IF;

        IF NEW.proof_kind = 'bank_stale_dated_non_honorable'
            AND (item_issue_date IS NULL OR NEW.confirmed_on < item_issue_date + 180) THEN
          RAISE EXCEPTION 'A stale-dated proof must be confirmed at least 180 days after the check date'
            USING ERRCODE = 'check_violation';
        END IF;

        IF NEW.operation_kind IN ('detached_check_reissue', 'detached_whole_payroll_void') THEN
          IF check_non_clearing_proof_identity(item_check_number) IS DISTINCT FROM NEW.normalized_check_number THEN
            RAISE EXCEPTION 'Proof must name the paycheck''s current check number' USING ERRCODE = 'check_violation';
          END IF;
          IF NEW.proof_kind = 'payer_destroyed_and_bank_positive_pay_voided' AND EXISTS (
            SELECT 1 FROM check_events ce
            WHERE ce.payroll_item_id = NEW.payroll_item_id AND ce.event_type = 'delivered'
              AND check_non_clearing_proof_identity(ce.check_number) = NEW.normalized_check_number
          ) THEN
            RAISE EXCEPTION 'A delivered check cannot be proven destroyed by the payer' USING ERRCODE = 'check_violation';
          END IF;
        ELSE
          SELECT * INTO prior FROM check_non_clearing_proofs WHERE id = NEW.prior_proof_id;
          IF NOT FOUND OR prior.company_id <> NEW.company_id OR prior.pay_period_id <> NEW.pay_period_id
              OR prior.payroll_item_id <> NEW.payroll_item_id OR prior.normalized_check_number <> NEW.normalized_check_number
              OR prior.original_amount_cents <> NEW.original_amount_cents THEN
            RAISE EXCEPTION 'A stop-payment renewal must extend proof of the same instrument' USING ERRCODE = 'check_violation';
          END IF;
          IF NEW.proof_kind NOT IN ('bank_stop_payment_confirmed', 'bank_dishonored_and_stop_placed') THEN
            RAISE EXCEPTION 'A stop-payment renewal must be a bank stop payment' USING ERRCODE = 'check_violation';
          END IF;
          IF NEW.stop_payment_expires_on IS NULL THEN
            RAISE EXCEPTION 'A stop-payment renewal needs its new expiry' USING ERRCODE = 'check_violation';
          END IF;
          IF EXISTS (
            SELECT 1 FROM check_non_clearing_proofs r
            WHERE r.company_id = NEW.company_id AND r.prior_proof_id = NEW.prior_proof_id
          ) THEN
            RAISE EXCEPTION 'A stop-payment renewal must extend the current tip of its chain' USING ERRCODE = 'check_violation';
          END IF;
        END IF;
        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS check_non_clearing_proofs_guard_insert ON check_non_clearing_proofs;
      CREATE TRIGGER check_non_clearing_proofs_guard_insert
        BEFORE INSERT ON check_non_clearing_proofs
        FOR EACH ROW EXECUTE FUNCTION guard_check_non_clearing_proof_insert();

      CREATE OR REPLACE FUNCTION protect_check_non_clearing_proofs() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        RAISE EXCEPTION 'Check non-clearing proof is append-only evidence'
          USING ERRCODE = 'check_violation';
      END;
      $$;

      DROP TRIGGER IF EXISTS check_non_clearing_proofs_append_only ON check_non_clearing_proofs;
      CREATE TRIGGER check_non_clearing_proofs_append_only
        BEFORE UPDATE OR DELETE ON check_non_clearing_proofs
        FOR EACH ROW EXECUTE FUNCTION protect_check_non_clearing_proofs();

      DROP TRIGGER IF EXISTS check_non_clearing_proofs_no_truncate ON check_non_clearing_proofs;
      CREATE TRIGGER check_non_clearing_proofs_no_truncate
        BEFORE TRUNCATE ON check_non_clearing_proofs
        FOR EACH STATEMENT EXECUTE FUNCTION protect_check_non_clearing_proofs();
    SQL
  end
end
