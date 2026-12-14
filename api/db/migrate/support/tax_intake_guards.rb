# frozen_string_literal: true

require "pg"

# Database guards for staged Public Personal Tax Intake (#987).
#
# - refuse_tax_organization_change (from TaxClientMasterGuards) pins
#   tax_intake_submissions.organization_id.
# - guard_tax_intake_submission_change (BEFORE INSERT OR UPDATE OR DELETE):
#   outside the Tax system scope a submission is inserted only pending review
#   with an open upload token and no client, return or review; its identity
#   and token never change; the anonymous intake scope may only grow its own
#   upload counters; a revoked token stays revoked; a reviewed submission is
#   final; and rows are never hard-deleted.
#
# The Tax policies (RlsTables::RLS_TAX_POLICY_OPTIONS) add the DB-layer
# token fence: the intake scope can insert or update its own submission only
# while it is pending review with an unrevoked, unexpired token, and can
# stage a tax_return_documents row only for that open submission.
module TaxIntakeGuards
  TABLE = "tax_intake_submissions"
  STATUSES = %w[pending_review approved_new merged kept_separate rejected].freeze
  CLIENT_STATUSES = %w[approved_new merged kept_separate].freeze
  SOURCES = %w[public_intake kiosk].freeze

  GUARD_FUNCTION_NAME = "guard_tax_intake_submission_change"
  GUARD_FUNCTION_SIGNATURE = "#{GUARD_FUNCTION_NAME}()".freeze
  GUARD_TRIGGER_NAME = "tax_intake_submissions_guarded"
  GUARD_ERROR = "tax_intake_submission_guarded"
  TRIGGER_FUNCTION_ATTRIBUTES = { security_definer: false, config: [ "search_path=pg_catalog, pg_temp" ] }.freeze
  FUNCTION_NAMES = [ GUARD_FUNCTION_NAME ].freeze

  # Set at submission and never changed by any runtime caller.
  IDENTITY_COLUMNS = %w[id source submitted_at upload_token_digest upload_token_expires_at created_at].freeze
  # The anonymous intake scope may change only the upload counters.
  REVIEW_COLUMNS = %w[
    status payload matched_tax_client_id tax_client_id tax_return_id upload_token_revoked_at reviewed_at reviewed_by_id
  ].freeze
  COUNTER_COLUMNS = %w[upload_files_count upload_bytes_total].freeze

  def self.organization_trigger_name
    "#{TABLE}_organization_pinned"
  end

  # include_legacy_source_id (p4.02, #994): only the Tax system scope (the
  # Phase 4 import) sets legacy_source_id, and it never changes after that.
  def self.schema_sql(schema, include_legacy_source_id: false)
    target = PG::Connection.quote_ident(schema)
    changed = ->(columns) { columns.map { |column| "NEW.#{column} IS DISTINCT FROM OLD.#{column}" }.join("\n          OR ") }
    identity = include_legacy_source_id ? IDENTITY_COLUMNS + %w[legacy_source_id] : IDENTITY_COLUMNS
    <<~SQL
      CREATE OR REPLACE TRIGGER #{organization_trigger_name}
        BEFORE UPDATE OF organization_id ON #{TABLE}
        FOR EACH ROW EXECUTE FUNCTION #{TaxClientMasterGuards::ORGANIZATION_TRIGGER_FUNCTION_NAME}();

      CREATE OR REPLACE FUNCTION #{GUARD_FUNCTION_NAME}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      BEGIN#{legacy_key_pinned_sql if include_legacy_source_id}
        IF COALESCE(current_setting('app.rls_mode', true), '') = 'tax_system'
          AND #{target}.app_try_tax_scope() IS NOT DISTINCT FROM 'system' THEN
          IF TG_OP = 'DELETE' THEN
            RETURN OLD;
          END IF;
          RETURN NEW;
        END IF;

        IF TG_OP = 'DELETE' THEN
          RAISE EXCEPTION '#{GUARD_ERROR}: intake submissions are kept, never removed'
            USING ERRCODE = 'insufficient_privilege';
        END IF;

        IF TG_OP = 'INSERT' THEN
          IF NEW.status IS DISTINCT FROM 'pending_review' OR NEW.upload_token_revoked_at IS NOT NULL
            OR NEW.tax_client_id IS NOT NULL OR NEW.tax_return_id IS NOT NULL
            OR NEW.reviewed_at IS NOT NULL OR NEW.reviewed_by_id IS NOT NULL
            OR NEW.upload_files_count <> 0 OR NEW.upload_bytes_total <> 0 THEN
            RAISE EXCEPTION '#{GUARD_ERROR}: a new intake submission starts pending review with an open upload token'
              USING ERRCODE = 'insufficient_privilege';
          END IF;#{legacy_insert_sql if include_legacy_source_id}
          RETURN NEW;
        END IF;

        IF #{changed.call(identity)} THEN
          RAISE EXCEPTION '#{GUARD_ERROR}: a submission''s identity and upload token never change'
            USING ERRCODE = 'insufficient_privilege';
        END IF;

        IF #{target}.app_try_tax_scope() IS NOT DISTINCT FROM 'intake_write' THEN
          IF #{changed.call(REVIEW_COLUMNS)}
            OR NEW.upload_files_count < OLD.upload_files_count OR NEW.upload_bytes_total < OLD.upload_bytes_total THEN
            RAISE EXCEPTION '#{GUARD_ERROR}: an intake session only records its own uploads'
              USING ERRCODE = 'insufficient_privilege';
          END IF;
          RETURN NEW;
        END IF;

        IF #{changed.call(COUNTER_COLUMNS)} THEN
          RAISE EXCEPTION '#{GUARD_ERROR}: upload counters change only with an upload'
            USING ERRCODE = 'insufficient_privilege';
        END IF;
        IF OLD.upload_token_revoked_at IS NOT NULL
          AND NEW.upload_token_revoked_at IS DISTINCT FROM OLD.upload_token_revoked_at THEN
          RAISE EXCEPTION '#{GUARD_ERROR}: a revoked upload token stays revoked'
            USING ERRCODE = 'insufficient_privilege';
        END IF;
        IF OLD.status <> 'pending_review' AND (#{changed.call(REVIEW_COLUMNS)}) THEN
          RAISE EXCEPTION '#{GUARD_ERROR}: a reviewed intake submission is final'
            USING ERRCODE = 'insufficient_privilege';
        END IF;
        RETURN NEW;
      END;
      $$;

      CREATE OR REPLACE TRIGGER #{GUARD_TRIGGER_NAME}
        BEFORE INSERT OR UPDATE OR DELETE ON #{TABLE}
        FOR EACH ROW EXECUTE FUNCTION #{GUARD_FUNCTION_NAME}();
    SQL
  end

  def self.legacy_insert_sql
    "\n    IF NEW.legacy_source_id IS NOT NULL THEN" \
      "\n      RAISE EXCEPTION '#{GUARD_ERROR}: only the Tax system scope imports a legacy submission'" \
      "\n        USING ERRCODE = 'insufficient_privilege';" \
      "\n    END IF;"
  end
  private_class_method :legacy_insert_sql

  # Even the Tax system scope can't change or clear a migrated row's
  # legacy key; it may only set one that is still NULL.
  def self.legacy_key_pinned_sql
    "\n  IF TG_OP = 'UPDATE' AND OLD.legacy_source_id IS NOT NULL" \
      "\n    AND NEW.legacy_source_id IS DISTINCT FROM OLD.legacy_source_id THEN" \
      "\n    RAISE EXCEPTION '#{GUARD_ERROR}: a migrated submission''s legacy key never changes'" \
      "\n      USING ERRCODE = 'insufficient_privilege';" \
      "\n  END IF;"
  end
  private_class_method :legacy_key_pinned_sql

  def self.drop_sql(schema)
    target = PG::Connection.quote_ident(schema)
    [
      "DROP TRIGGER IF EXISTS #{GUARD_TRIGGER_NAME} ON #{target}.#{TABLE};",
      "DROP TRIGGER IF EXISTS #{organization_trigger_name} ON #{target}.#{TABLE};",
      "DROP FUNCTION IF EXISTS #{target}.#{GUARD_FUNCTION_SIGNATURE};"
    ].join("\n")
  end
end
