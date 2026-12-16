# frozen_string_literal: true

require "pg"

# Database guards for Tax workflow stages and Tax returns (#972).
#
# - refuse_tax_organization_change (from TaxClientMasterGuards) pins
#   organization_id on every table here, whoever runs the update. Children
#   are also pinned by composite (parent_id, organization_id) foreign keys.
# - enforce_tax_return_signature_before_entry (BEFORE INSERT OR UPDATE OF
#   tax_workflow_stage_id, signature_status on tax_returns): a return can't
#   enter, or lose its signature while in, a stage flagged
#   requires_signature_before_entry unless signature_status is signed or
#   waived. It reads the stage's flag, never its slug, so renaming or
#   reordering stages can't bypass it, and a stage it can't read fails
#   closed. It locks the stage FOR SHARE, so a concurrent change to the flag
#   (which locks the stage FOR UPDATE) waits or is seen; no write skew. The tax_returns_signature_before_filing check refuses a filed
#   status or filed_at without a signature in the row itself.
# - Workflow events are append-only, like tax_audit_logs:
#   tax_return_workflow_events_append_only (BEFORE UPDATE OR DELETE) and
#   tax_return_workflow_events_no_truncate (BEFORE TRUNCATE) refuse every
#   change unless both current_user and session_user hold the table owner
#   role AND app.tax_return_workflow_event_owner_escape_hatch =
#   'allow_owner_mutation', which payroll_app can never satisfy. payroll_app
#   keeps SELECT and INSERT only.
# - stamp_tax_return_workflow_event (BEFORE INSERT): created_at and
#   occurred_at are the database's clock, and legacy actor fields are
#   accepted only in the Tax system scope (Phase 4 imports), so a runtime
#   caller can't backdate an event or claim a former employee's name.
module TaxReturnWorkflowGuards
  TABLES = %w[tax_workflow_stages tax_returns tax_return_income_sources tax_return_workflow_events].freeze
  EVENTS_TABLE = "tax_return_workflow_events"

  SIGNATURE_FUNCTION_NAME = "enforce_tax_return_signature_before_entry"
  SIGNATURE_FUNCTION_SIGNATURE = "#{SIGNATURE_FUNCTION_NAME}()".freeze
  SIGNATURE_TRIGGER_NAME = "tax_returns_signature_before_entry"
  SIGNATURE_ERROR = "tax_return_signature_required"

  APPEND_ONLY_FUNCTION_NAME = "protect_tax_return_workflow_events_append_only"
  APPEND_ONLY_FUNCTION_SIGNATURE = "#{APPEND_ONLY_FUNCTION_NAME}()".freeze
  # Trigger name => pg_trigger.tgtype (BEFORE UPDATE OR DELETE FOR EACH ROW;
  # BEFORE TRUNCATE FOR EACH STATEMENT).
  APPEND_ONLY_TRIGGERS = {
    "tax_return_workflow_events_append_only" => 27, "tax_return_workflow_events_no_truncate" => 34
  }.freeze
  OWNER_ESCAPE_HATCH_GUC = "app.tax_return_workflow_event_owner_escape_hatch"
  OWNER_ESCAPE_HATCH_VALUE = "allow_owner_mutation"

  STAMP_FUNCTION_NAME = "stamp_tax_return_workflow_event"
  STAMP_FUNCTION_SIGNATURE = "#{STAMP_FUNCTION_NAME}()".freeze
  STAMP_TRIGGER_NAME = "tax_return_workflow_events_stamp"

  TRIGGER_FUNCTION_ATTRIBUTES = { security_definer: false, config: [ "search_path=pg_catalog, pg_temp" ] }.freeze
  FUNCTION_NAMES = [ SIGNATURE_FUNCTION_NAME, APPEND_ONLY_FUNCTION_NAME, STAMP_FUNCTION_NAME ].freeze

  def self.organization_trigger_name(table)
    "#{table}_organization_pinned"
  end

  # include_legacy_source_id (p4.02, #994): only the Tax system scope (the
  # Phase 4 import) inserts an event with a legacy_source_id; the
  # append-only triggers already keep it from changing.
  def self.schema_sql(schema, include_legacy_source_id: false)
    [ organization_trigger_sql, signature_sql(schema), events_sql(schema, include_legacy_source_id:) ].join("\n")
  end

  def self.organization_trigger_sql
    TABLES.map do |table|
      <<~SQL
        CREATE OR REPLACE TRIGGER #{organization_trigger_name(table)}
          BEFORE UPDATE OF organization_id ON #{table}
          FOR EACH ROW EXECUTE FUNCTION #{TaxClientMasterGuards::ORGANIZATION_TRIGGER_FUNCTION_NAME}();
      SQL
    end.join("\n")
  end

  def self.signature_sql(schema)
    target = PG::Connection.quote_ident(schema)
    <<~SQL
      CREATE OR REPLACE FUNCTION #{SIGNATURE_FUNCTION_NAME}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      DECLARE
        v_requires boolean;
      BEGIN
        IF NEW.tax_workflow_stage_id IS NULL OR NEW.signature_status IN ('signed', 'waived') THEN
          RETURN NEW;
        END IF;
        IF TG_OP = 'UPDATE' AND NEW.tax_workflow_stage_id IS NOT DISTINCT FROM OLD.tax_workflow_stage_id
          AND NEW.signature_status IS NOT DISTINCT FROM OLD.signature_status THEN
          RETURN NEW;
        END IF;

        SELECT s.requires_signature_before_entry INTO v_requires
        FROM #{target}.tax_workflow_stages s
        WHERE s.id = NEW.tax_workflow_stage_id AND s.organization_id = NEW.organization_id
        FOR SHARE;

        IF v_requires IS DISTINCT FROM false THEN
          RAISE EXCEPTION '#{SIGNATURE_ERROR}: the stage requires a signed or waived signature before entry'
            USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
      END;
      $$;

      CREATE OR REPLACE TRIGGER #{SIGNATURE_TRIGGER_NAME}
        BEFORE INSERT OR UPDATE OF tax_workflow_stage_id, signature_status ON tax_returns
        FOR EACH ROW EXECUTE FUNCTION #{SIGNATURE_FUNCTION_NAME}();
    SQL
  end

  def self.events_sql(schema, include_legacy_source_id: false)
    target = PG::Connection.quote_ident(schema)
    <<~SQL
      CREATE OR REPLACE FUNCTION #{APPEND_ONLY_FUNCTION_NAME}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      DECLARE
        v_owner oid;
      BEGIN
        SELECT relowner INTO v_owner FROM pg_class WHERE oid = TG_RELID;

        IF COALESCE(pg_has_role(current_user, v_owner, 'USAGE'), false)
          AND COALESCE(pg_has_role(session_user, v_owner, 'USAGE'), false)
          AND COALESCE(current_setting('#{OWNER_ESCAPE_HATCH_GUC}', true), '') = '#{OWNER_ESCAPE_HATCH_VALUE}' THEN
          IF TG_OP = 'DELETE' THEN
            RETURN OLD;
          ELSIF TG_OP = 'UPDATE' THEN
            RETURN NEW;
          ELSE
            RETURN NULL;
          END IF;
        END IF;

        RAISE EXCEPTION 'tax_return_workflow_events are append-only and cannot be modified or deleted'
          USING ERRCODE = 'check_violation';
      END;
      $$;

      CREATE OR REPLACE TRIGGER tax_return_workflow_events_append_only
        BEFORE UPDATE OR DELETE ON #{EVENTS_TABLE}
        FOR EACH ROW EXECUTE FUNCTION #{APPEND_ONLY_FUNCTION_NAME}();

      CREATE OR REPLACE TRIGGER tax_return_workflow_events_no_truncate
        BEFORE TRUNCATE ON #{EVENTS_TABLE}
        FOR EACH STATEMENT EXECUTE FUNCTION #{APPEND_ONLY_FUNCTION_NAME}();

      CREATE OR REPLACE FUNCTION #{STAMP_FUNCTION_NAME}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      BEGIN
        NEW.created_at := CURRENT_TIMESTAMP;
        IF COALESCE(current_setting('app.rls_mode', true), '') = 'tax_system'
          AND #{target}.app_try_tax_scope() IS NOT DISTINCT FROM 'system' THEN
          NEW.occurred_at := COALESCE(NEW.occurred_at, CURRENT_TIMESTAMP);
          RETURN NEW;
        END IF;
        IF NEW.legacy_actor_name IS NOT NULL OR NEW.legacy_actor_email IS NOT NULL THEN
          RAISE EXCEPTION 'tax_return_workflow_events accept legacy actor fields only in the Tax system scope'
            USING ERRCODE = 'insufficient_privilege';
        END IF;#{legacy_insert_sql if include_legacy_source_id}
        NEW.occurred_at := CURRENT_TIMESTAMP;
        RETURN NEW;
      END;
      $$;

      CREATE OR REPLACE TRIGGER #{STAMP_TRIGGER_NAME}
        BEFORE INSERT ON #{EVENTS_TABLE}
        FOR EACH ROW EXECUTE FUNCTION #{STAMP_FUNCTION_NAME}();

      REVOKE ALL ON TABLE #{target}.#{EVENTS_TABLE} FROM PUBLIC;

      DO $tax_return_workflow_event_grants$
      BEGIN
        IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'payroll_app') THEN
          REVOKE UPDATE, DELETE, TRUNCATE ON TABLE #{target}.#{EVENTS_TABLE} FROM payroll_app;
          GRANT SELECT, INSERT ON TABLE #{target}.#{EVENTS_TABLE} TO payroll_app;
        END IF;
      END;
      $tax_return_workflow_event_grants$;
    SQL
  end

  def self.legacy_insert_sql
    "\n  IF NEW.legacy_source_id IS NOT NULL THEN" \
      "\n    RAISE EXCEPTION 'tax_return_workflow_events accept legacy_source_id only in the Tax system scope'" \
      "\n      USING ERRCODE = 'insufficient_privilege';" \
      "\n  END IF;"
  end
  private_class_method :legacy_insert_sql

  def self.drop_sql(schema)
    target = PG::Connection.quote_ident(schema)
    triggers = TABLES.map { |table| "DROP TRIGGER IF EXISTS #{organization_trigger_name(table)} ON #{target}.#{table};" }
    [
      "DROP TRIGGER IF EXISTS #{STAMP_TRIGGER_NAME} ON #{target}.#{EVENTS_TABLE};",
      *APPEND_ONLY_TRIGGERS.keys.map { |name| "DROP TRIGGER IF EXISTS #{name} ON #{target}.#{EVENTS_TABLE};" },
      "DROP TRIGGER IF EXISTS #{SIGNATURE_TRIGGER_NAME} ON #{target}.tax_returns;",
      *triggers,
      "DROP FUNCTION IF EXISTS #{target}.#{STAMP_FUNCTION_SIGNATURE};",
      "DROP FUNCTION IF EXISTS #{target}.#{APPEND_ONLY_FUNCTION_SIGNATURE};",
      "DROP FUNCTION IF EXISTS #{target}.#{SIGNATURE_FUNCTION_SIGNATURE};"
    ].join("\n")
  end
end
