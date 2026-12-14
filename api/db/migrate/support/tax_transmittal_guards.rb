# frozen_string_literal: true

require "pg"

# Database guards for Tax transmittals, Tax Practice settings and Tax
# Practice notifications (#978).
#
# - refuse_tax_organization_change (from TaxClientMasterGuards) pins
#   organization_id on every table here, whoever runs the update.
# - guard_tax_transmittal_lifecycle (BEFORE UPDATE OR DELETE on
#   tax_transmittals): a transmittal keeps its client and number for life,
#   its status only moves forward (draft, sent, acknowledged), its contents
#   (items, return, recipient, notes, date) stop changing once it is sent,
#   and only a draft can be deleted. No scope is exempt, the Tax system
#   scope included.
# - refuse_tax_legacy_fields_outside_system (BEFORE INSERT OR UPDATE): the
#   columns named in the trigger's arguments (legacy_* provenance kept for
#   Phase 4 imports) can be set or changed only in the Tax system scope, so
#   a runtime caller can't claim a former employee's name or a legacy ID.
module TaxTransmittalGuards
  TABLES = %w[tax_practice_settings tax_transmittals tax_practice_notifications].freeze
  TRANSMITTALS_TABLE = "tax_transmittals"

  LIFECYCLE_FUNCTION_NAME = "guard_tax_transmittal_lifecycle"
  LIFECYCLE_FUNCTION_SIGNATURE = "#{LIFECYCLE_FUNCTION_NAME}()".freeze
  LIFECYCLE_TRIGGER_NAME = "tax_transmittals_lifecycle"
  LIFECYCLE_ERROR = "tax_transmittal_lifecycle"

  LEGACY_FUNCTION_NAME = "refuse_tax_legacy_fields_outside_system"
  LEGACY_FUNCTION_SIGNATURE = "#{LEGACY_FUNCTION_NAME}()".freeze
  # Table => the columns only the Tax system scope may write.
  LEGACY_COLUMNS = {
    "tax_transmittals" => %w[legacy_created_by_name legacy_source_id],
    "tax_practice_notifications" => %w[legacy_source_id]
  }.freeze

  TRIGGER_FUNCTION_ATTRIBUTES = { security_definer: false, config: [ "search_path=pg_catalog, pg_temp" ] }.freeze
  FUNCTION_NAMES = [ LIFECYCLE_FUNCTION_NAME, LEGACY_FUNCTION_NAME ].freeze

  def self.organization_trigger_name(table)
    "#{table}_organization_pinned"
  end

  def self.legacy_trigger_name(table)
    "#{table}_legacy_fields"
  end

  def self.schema_sql(schema)
    [ organization_trigger_sql, lifecycle_sql, legacy_sql(schema) ].join("\n")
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

  def self.lifecycle_sql
    <<~SQL
      CREATE OR REPLACE FUNCTION #{LIFECYCLE_FUNCTION_NAME}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      DECLARE
        v_old_rank integer;
        v_new_rank integer;
      BEGIN
        IF TG_OP = 'DELETE' THEN
          IF OLD.status <> 'draft' THEN
            RAISE EXCEPTION '#{LIFECYCLE_ERROR}: only a draft transmittal can be deleted'
              USING ERRCODE = 'check_violation';
          END IF;
          RETURN OLD;
        END IF;

        IF NEW.tax_client_id IS DISTINCT FROM OLD.tax_client_id
          OR NEW.transmittal_number IS DISTINCT FROM OLD.transmittal_number
          OR NEW.sequence_year IS DISTINCT FROM OLD.sequence_year
          OR NEW.sequence_number IS DISTINCT FROM OLD.sequence_number THEN
          RAISE EXCEPTION '#{LIFECYCLE_ERROR}: a transmittal keeps its client and number'
            USING ERRCODE = 'check_violation';
        END IF;

        v_old_rank := CASE OLD.status WHEN 'draft' THEN 0 WHEN 'sent' THEN 1 ELSE 2 END;
        v_new_rank := CASE NEW.status WHEN 'draft' THEN 0 WHEN 'sent' THEN 1 ELSE 2 END;
        IF v_new_rank < v_old_rank THEN
          RAISE EXCEPTION '#{LIFECYCLE_ERROR}: status moves forward only (draft, sent, acknowledged)'
            USING ERRCODE = 'check_violation';
        END IF;

        IF OLD.status <> 'draft' AND (
          NEW.items IS DISTINCT FROM OLD.items OR NEW.tax_return_id IS DISTINCT FROM OLD.tax_return_id
          OR NEW.recipient_name IS DISTINCT FROM OLD.recipient_name OR NEW.recipient_email IS DISTINCT FROM OLD.recipient_email
          OR NEW.notes IS DISTINCT FROM OLD.notes OR NEW.transmittal_date IS DISTINCT FROM OLD.transmittal_date
        ) THEN
          RAISE EXCEPTION '#{LIFECYCLE_ERROR}: a sent transmittal''s contents can''t change'
            USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
      END;
      $$;

      CREATE OR REPLACE TRIGGER #{LIFECYCLE_TRIGGER_NAME}
        BEFORE UPDATE OR DELETE ON #{TRANSMITTALS_TABLE}
        FOR EACH ROW EXECUTE FUNCTION #{LIFECYCLE_FUNCTION_NAME}();
    SQL
  end

  def self.legacy_sql(schema)
    target = PG::Connection.quote_ident(schema)
    triggers = LEGACY_COLUMNS.map do |table, columns|
      <<~SQL
        CREATE OR REPLACE TRIGGER #{legacy_trigger_name(table)}
          BEFORE INSERT OR UPDATE ON #{table}
          FOR EACH ROW EXECUTE FUNCTION #{LEGACY_FUNCTION_NAME}(#{columns.map { |column| "'#{column}'" }.join(', ')});
      SQL
    end
    <<~SQL
      CREATE OR REPLACE FUNCTION #{LEGACY_FUNCTION_NAME}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      DECLARE
        v_column text;
        v_new jsonb := to_jsonb(NEW);
        v_old jsonb := CASE WHEN TG_OP = 'UPDATE' THEN to_jsonb(OLD) ELSE '{}'::jsonb END;
      BEGIN
        IF COALESCE(current_setting('app.rls_mode', true), '') = 'tax_system'
          AND #{target}.app_try_tax_scope() IS NOT DISTINCT FROM 'system' THEN
          RETURN NEW;
        END IF;
        FOREACH v_column IN ARRAY TG_ARGV LOOP
          IF COALESCE(v_new -> v_column, 'null'::jsonb) IS DISTINCT FROM COALESCE(v_old -> v_column, 'null'::jsonb) THEN
            RAISE EXCEPTION '% accepts % only in the Tax system scope', TG_TABLE_NAME, v_column
              USING ERRCODE = 'insufficient_privilege';
          END IF;
        END LOOP;
        RETURN NEW;
      END;
      $$;

      #{triggers.join("\n")}
    SQL
  end

  def self.drop_sql(schema)
    target = PG::Connection.quote_ident(schema)
    [
      *LEGACY_COLUMNS.keys.map { |table| "DROP TRIGGER IF EXISTS #{legacy_trigger_name(table)} ON #{target}.#{table};" },
      "DROP TRIGGER IF EXISTS #{LIFECYCLE_TRIGGER_NAME} ON #{target}.#{TRANSMITTALS_TABLE};",
      *TABLES.map { |table| "DROP TRIGGER IF EXISTS #{organization_trigger_name(table)} ON #{target}.#{table};" },
      "DROP FUNCTION IF EXISTS #{target}.#{LEGACY_FUNCTION_SIGNATURE};",
      "DROP FUNCTION IF EXISTS #{target}.#{LIFECYCLE_FUNCTION_SIGNATURE};"
    ].join("\n")
  end
end
