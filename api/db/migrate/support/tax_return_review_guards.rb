# frozen_string_literal: true

require "pg"

# Serializes changes to a return against changes to its stage's review flag.
# The approval is an append-only workflow event for this version of this
# return. A return may lose its approval, but the event remains in history.
module TaxReturnReviewGuards
  STAGE_ERROR = "tax_stage_has_unapproved_returns"
  EDIT_ERROR = "tax_return_reviewed_fields_changed"
  APPROVAL_ERROR = "tax_return_invalid_approval"
  REVIEW_ERROR = "tax_return_review_required"
  FILING_CHECK = "tax_returns_review_before_filing"
  FILED_STATUSES = %w[filed_drt filed_irs paper_filed accepted rejected].freeze
  DEFAULT_STAGE_KEYS = %w[ready_to_sign filing ready_for_pickup complete].freeze
  POLICIES = %w[nobody admins_with_reason anyone_with_reason].freeze
  FUNCTION_NAMES = %w[enforce_tax_return_review enforce_tax_stage_review_flag].freeze
  TRIGGER_FUNCTION_ATTRIBUTES = { security_definer: false, config: [ "search_path=pg_catalog, pg_temp" ] }.freeze
  TRIGGERS = {
    "tax_returns_workflow_review_guard" => [ "tax_returns", FUNCTION_NAMES[0], 23, nil ],
    "tax_workflow_stages_review_guard" => [ "tax_workflow_stages", FUNCTION_NAMES[1], 19, "requires_review_before_entry" ]
  }.freeze

  def self.filed_statuses_sql
    FILED_STATUSES.map { |status| "'#{status}'" }.join(", ")
  end

  def self.schema_sql(schema)
    target = PG::Connection.quote_ident(schema)
    <<~SQL
      CREATE OR REPLACE FUNCTION #{FUNCTION_NAMES[0]}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      DECLARE
        needs_review boolean := false;
        fields_changed boolean := false;
        sent_back boolean := false;
        imported_past_review boolean := false;
        previous_preparers bigint[] := ARRAY[]::bigint[];
        historical_import boolean := NEW.legacy_source_id IS NOT NULL
          AND current_setting('app.rls_mode', true) IS NOT DISTINCT FROM 'tax_system'
          AND current_setting('app.tax_scope', true) IS NOT DISTINCT FROM 'system'
          AND current_setting('app.tax_return_history_import', true) IS NOT DISTINCT FROM 'on';
      BEGIN
        IF TG_OP = 'UPDATE' THEN
          IF historical_import AND (OLD.review_approval_event_id IS NOT NULL OR EXISTS (
            SELECT 1 FROM #{target}.tax_return_workflow_events e
            WHERE e.organization_id = OLD.organization_id AND e.tax_return_id = OLD.id
              AND e.event_type IN ('approved', 'sent_back') AND e.actor_type = 'staff' AND e.legacy_source_id IS NULL
          )) THEN
            RAISE EXCEPTION 'tax_return_review_import_protected: this return was reviewed in Payroll'
              USING ERRCODE = 'check_violation';
          END IF;
          fields_changed := ROW(NEW.tax_year, NEW.form_type, NEW.return_type, NEW.jurisdiction,
            NEW.tax_outcome_status, NEW.tax_outcome_amount_cents) IS DISTINCT FROM
            ROW(OLD.tax_year, OLD.form_type, OLD.return_type, OLD.jurisdiction,
            OLD.tax_outcome_status, OLD.tax_outcome_amount_cents);
          previous_preparers := array_remove(OLD.review_preparer_ids || OLD.assigned_to_id, NULL);

          IF NOT fields_changed
            AND NEW.tax_workflow_stage_id IS NOT DISTINCT FROM OLD.tax_workflow_stage_id
            AND NEW.assigned_to_id IS NOT DISTINCT FROM OLD.assigned_to_id
            AND NEW.review_approval_event_id IS NOT DISTINCT FROM OLD.review_approval_event_id
            AND NEW.review_rule_exempt IS NOT DISTINCT FROM OLD.review_rule_exempt
            AND NEW.review_preparer_ids IS NOT DISTINCT FROM OLD.review_preparer_ids THEN
            RETURN NEW;
          END IF;
        END IF;

        IF NEW.tax_workflow_stage_id IS NOT NULL THEN
          SELECT s.requires_review_before_entry INTO needs_review
          FROM #{target}.tax_workflow_stages s
          WHERE s.id = NEW.tax_workflow_stage_id AND s.organization_id = NEW.organization_id
          FOR SHARE;
          IF NOT FOUND THEN
            RAISE EXCEPTION 'fk_tax_returns_tax_workflow_stage_tenant: stage unavailable' USING ERRCODE = 'foreign_key_violation';
          END IF;
        END IF;

        imported_past_review := historical_import AND NEW.review_rule_exempt AND NEW.return_type <> 'notice'
          AND (needs_review OR NEW.filed_at IS NOT NULL OR NEW.filing_status IN (#{filed_statuses_sql}));
        IF NEW.review_rule_exempt AND (TG_OP = 'INSERT' OR NOT OLD.review_rule_exempt OR historical_import) THEN
          IF NOT imported_past_review THEN
            RAISE EXCEPTION 'tax_return_review_exemption: only historical imports can set the mark'
              USING ERRCODE = 'check_violation';
          END IF;
        END IF;

        IF TG_OP = 'UPDATE' THEN
          IF fields_changed AND needs_review AND NOT imported_past_review
            AND NOT (historical_import AND NEW.return_type = 'notice')
            AND NOT (OLD.return_type = 'notice' AND NEW.return_type = 'notice') THEN
            RAISE EXCEPTION '#{EDIT_ERROR}: send it back before changing the return' USING ERRCODE = 'check_violation';
          END IF;
          sent_back := NOT needs_review AND NEW.tax_workflow_stage_id IS DISTINCT FROM OLD.tax_workflow_stage_id;
          IF fields_changed OR sent_back THEN
            NEW.review_approval_event_id := NULL;
            NEW.review_rule_exempt := imported_past_review;
          ELSIF NEW.review_approval_event_id IS DISTINCT FROM OLD.review_approval_event_id
            AND NEW.review_approval_event_id IS NOT NULL THEN
            IF OLD.review_approval_event_id IS NOT NULL OR NOT EXISTS (
              SELECT 1 FROM #{target}.tax_return_workflow_events e
              CROSS JOIN LATERAL #{target}.tax_staff_grant_lookup(e.actor_user_id, e.organization_id) g
              JOIN #{target}.tax_practice_settings p ON p.organization_id = e.organization_id
              WHERE e.id = NEW.review_approval_event_id
                AND e.tax_return_id = NEW.id AND e.organization_id = NEW.organization_id
                AND e.event_type = 'approved' AND e.actor_type = 'staff' AND e.legacy_source_id IS NULL
                AND e.metadata->>'return_version' = to_char(OLD.updated_at, 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"')
                AND (g.tax_role = 'admin' OR e.actor_user_id = OLD.reviewed_by_id)
                AND (
                  (cardinality(previous_preparers) > 0 AND NOT e.actor_user_id = ANY(previous_preparers)
                    AND e.actor_user_id IS DISTINCT FROM NEW.assigned_to_id)
                  OR (
                    (p.self_approval_policy = 'anyone_with_reason' OR
                      (p.self_approval_policy = 'admins_with_reason' AND g.tax_role = 'admin'))
                    AND e.description LIKE 'Approved their own work: %'
                    AND char_length(btrim(substr(e.description, 26))) BETWEEN 3 AND 300
                  )
                )
            ) THEN
              RAISE EXCEPTION '#{APPROVAL_ERROR}: an approval event for this version is required'
                USING ERRCODE = 'check_violation';
            END IF;
          END IF;
          IF NEW.updated_at <= OLD.updated_at AND (fields_changed OR sent_back
            OR NEW.review_approval_event_id IS DISTINCT FROM OLD.review_approval_event_id
            OR NEW.review_rule_exempt IS DISTINCT FROM OLD.review_rule_exempt) THEN
            NEW.updated_at := OLD.updated_at + interval '1 microsecond';
          END IF;
        ELSIF NEW.review_approval_event_id IS NOT NULL THEN
          RAISE EXCEPTION '#{APPROVAL_ERROR}: save the return before approving it' USING ERRCODE = 'check_violation';
        END IF;

        IF historical_import THEN
          previous_preparers := previous_preparers || NEW.review_preparer_ids;
        END IF;
        NEW.review_preparer_ids := ARRAY(
          SELECT DISTINCT preparer_id
          FROM unnest(previous_preparers || NEW.assigned_to_id) AS preparer_id
          WHERE preparer_id IS NOT NULL ORDER BY preparer_id
        );
        IF needs_review AND NEW.return_type <> 'notice' AND NEW.review_approval_event_id IS NULL AND NOT NEW.review_rule_exempt THEN
          RAISE EXCEPTION '#{REVIEW_ERROR}: an approval is required before stage entry' USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
      END;
      $$;

      CREATE OR REPLACE FUNCTION #{FUNCTION_NAMES[1]}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      BEGIN
        IF NEW.requires_review_before_entry AND NOT OLD.requires_review_before_entry AND EXISTS (
          SELECT 1 FROM #{target}.tax_returns r
          WHERE r.organization_id = NEW.organization_id AND r.tax_workflow_stage_id = NEW.id
            AND r.return_type <> 'notice' AND r.review_approval_event_id IS NULL AND NOT r.review_rule_exempt
        ) THEN
          RAISE EXCEPTION '#{STAGE_ERROR}: returns in this stage still need approval' USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
      END;
      $$;

      CREATE OR REPLACE TRIGGER tax_returns_workflow_review_guard BEFORE INSERT OR UPDATE ON tax_returns
        FOR EACH ROW EXECUTE FUNCTION #{FUNCTION_NAMES[0]}();
      CREATE OR REPLACE TRIGGER tax_workflow_stages_review_guard
        BEFORE UPDATE OF requires_review_before_entry ON tax_workflow_stages
        FOR EACH ROW EXECUTE FUNCTION #{FUNCTION_NAMES[1]}();
    SQL
  end

  def self.runtime_failures(connection)
    failures = TRIGGERS.filter_map do |trigger, (table, function, timing, column)|
      fired_on = if column
        "cardinality(t.tgattr::int2[]) = 1 AND (SELECT attnum FROM pg_attribute WHERE attrelid = t.tgrelid " \
          "AND attname = #{connection.quote(column)} AND NOT attisdropped) = ANY(t.tgattr::int2[])"
      else
        "cardinality(t.tgattr::int2[]) = 0"
      end
      ready = connection.select_value(<<~SQL)
        SELECT EXISTS (
          SELECT 1 FROM pg_trigger t JOIN pg_proc p ON p.oid = t.tgfoid
          WHERE t.tgname = #{connection.quote(trigger)} AND t.tgrelid = to_regclass(#{connection.quote(table)})
            AND t.tgfoid = to_regprocedure(#{connection.quote("#{function}()")}) AND t.tgtype = #{timing}
            AND t.tgenabled IN ('O', 'A') AND NOT t.tgisinternal AND t.tgqual IS NULL AND #{fired_on}
            AND NOT p.prosecdef AND p.proconfig = ARRAY['search_path=pg_catalog, pg_temp']::text[]
        )
      SQL
      "#{trigger} is missing, disabled or changed" unless ready == true
    end
    filed_check = connection.select_value(<<~SQL)
      SELECT EXISTS (
        SELECT 1 FROM pg_constraint WHERE conrelid = to_regclass('tax_returns')
          AND conname = #{connection.quote(FILING_CHECK)} AND contype = 'c' AND convalidated
      )
    SQL
    failures << "#{FILING_CHECK} is missing or unvalidated" unless filed_check == true
    failures
  end

  def self.drop_sql(schema)
    target = PG::Connection.quote_ident(schema)
    triggers = TRIGGERS.map { |trigger, (table, *)| "DROP TRIGGER IF EXISTS #{trigger} ON #{target}.#{table};" }
    functions = FUNCTION_NAMES.map { |name| "DROP FUNCTION IF EXISTS #{target}.#{name}();" }
    (triggers + functions).join("\n")
  end
end
