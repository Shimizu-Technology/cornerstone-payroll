# frozen_string_literal: true

require "pg"

# Database guards for §7216-safe Invoice Center links (#976). An invoice or
# invoice recipient a Tax return created carries tax_practice_origin = true,
# and every Payroll, AI and finance API surface leaves it out.
#
# - keep_invoice_tax_practice_origin (BEFORE UPDATE OF tax_practice_origin on
#   invoices and invoice_recipients): the tag is set when the row is created
#   and never changes, in any scope, so a Tax invoice can't be un-hidden and
#   Payroll history can't be pulled into Tax.
# - refuse_tax_practice_invoice_automation (BEFORE INSERT OR UPDATE on
#   invoice_recurrences and invoice_send_schedules): no live recurrence or
#   send schedule on a tagged invoice, or on an invoice whose recipient is
#   tagged, so a taxpayer's email never reaches Payroll-visible invoice
#   events. A recurrence may still be deactivated and a schedule cancelled.
# - require_tax_invoice_for_tax_recipient (BEFORE INSERT OR UPDATE OF
#   invoice_recipient_id, tax_practice_origin on invoices): a tagged
#   recipient is billed only on a tagged invoice, so no Payroll-visible
#   invoice can carry a taxpayer's name or email.
# - require_tax_practice_linked_invoice (BEFORE INSERT OR UPDATE OF
#   linked_invoice_id on tax_returns): a return links only to a tagged invoice
#   of its own organization. The composite (linked_invoice_id,
#   organization_id) foreign key keeps the organization too.
module InvoiceTaxPracticeOriginGuards
  TAGGED_TABLES = %w[invoices invoice_recipients].freeze
  AUTOMATION_TABLES = %w[invoice_recurrences invoice_send_schedules].freeze

  ORIGIN_FUNCTION_NAME = "keep_invoice_tax_practice_origin"
  AUTOMATION_FUNCTION_NAME = "refuse_tax_practice_invoice_automation"
  RECIPIENT_FUNCTION_NAME = "require_tax_invoice_for_tax_recipient"
  RECIPIENT_TRIGGER_NAME = "invoices_tax_practice_recipient_tagged"
  LINK_FUNCTION_NAME = "require_tax_practice_linked_invoice"
  LINK_TRIGGER_NAME = "tax_returns_linked_invoice_tagged"
  FUNCTION_NAMES = [ ORIGIN_FUNCTION_NAME, AUTOMATION_FUNCTION_NAME, RECIPIENT_FUNCTION_NAME, LINK_FUNCTION_NAME ].freeze
  TRIGGER_FUNCTION_ATTRIBUTES = { security_definer: false, config: [ "search_path=pg_catalog, pg_temp" ] }.freeze

  ORIGIN_ERROR = "invoice_tax_practice_origin_fixed"
  AUTOMATION_ERROR = "tax_practice_invoice_automation_refused"
  RECIPIENT_ERROR = "tax_practice_recipient_needs_tax_invoice"
  LINK_ERROR = "tax_return_linked_invoice_untagged"

  def self.origin_trigger_name(table)
    "#{table}_tax_practice_origin_fixed"
  end

  def self.automation_trigger_name(table)
    "#{table}_tax_practice_refused"
  end

  def self.schema_sql(schema)
    target = PG::Connection.quote_ident(schema)
    origin_triggers = TAGGED_TABLES.map do |table|
      <<~SQL
        CREATE OR REPLACE TRIGGER #{origin_trigger_name(table)}
          BEFORE UPDATE OF tax_practice_origin ON #{table}
          FOR EACH ROW EXECUTE FUNCTION #{ORIGIN_FUNCTION_NAME}();
      SQL
    end
    automation_triggers = AUTOMATION_TABLES.map do |table|
      <<~SQL
        CREATE OR REPLACE TRIGGER #{automation_trigger_name(table)}
          BEFORE INSERT OR UPDATE ON #{table}
          FOR EACH ROW EXECUTE FUNCTION #{AUTOMATION_FUNCTION_NAME}();
      SQL
    end
    <<~SQL
      CREATE OR REPLACE FUNCTION #{ORIGIN_FUNCTION_NAME}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      BEGIN
        IF OLD.tax_practice_origin IS DISTINCT FROM NEW.tax_practice_origin THEN
          RAISE EXCEPTION '#{ORIGIN_ERROR}: % keeps the tax_practice_origin it was created with', TG_TABLE_NAME
            USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
      END;
      $$;

      #{origin_triggers.join("\n")}
      CREATE OR REPLACE FUNCTION #{AUTOMATION_FUNCTION_NAME}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      DECLARE
        v_invoice_id bigint;
        v_live boolean;
      BEGIN
        -- A recurrence is live while active; a schedule until it is sent,
        -- failed or cancelled.
        IF TG_TABLE_NAME = 'invoice_recurrences' THEN
          v_invoice_id := (to_jsonb(NEW) ->> 'source_invoice_id')::bigint;
          v_live := (to_jsonb(NEW) ->> 'active')::boolean;
        ELSE
          v_invoice_id := (to_jsonb(NEW) ->> 'invoice_id')::bigint;
          v_live := (to_jsonb(NEW) ->> 'status') IN ('pending', 'queued', 'sending');
        END IF;
        IF (TG_OP = 'INSERT' OR v_live) AND EXISTS (
          SELECT 1 FROM #{target}.invoices i
          JOIN #{target}.invoice_recipients r ON r.id = i.invoice_recipient_id
          WHERE i.id = v_invoice_id AND (i.tax_practice_origin OR r.tax_practice_origin)
        ) THEN
          RAISE EXCEPTION '#{AUTOMATION_ERROR}: Tax Practice invoices use PDF or manual delivery, never %', TG_TABLE_NAME
            USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
      END;
      $$;

      #{automation_triggers.join("\n")}
      CREATE OR REPLACE FUNCTION #{RECIPIENT_FUNCTION_NAME}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      BEGIN
        IF NOT NEW.tax_practice_origin AND EXISTS (
          SELECT 1 FROM #{target}.invoice_recipients r WHERE r.id = NEW.invoice_recipient_id AND r.tax_practice_origin
        ) THEN
          RAISE EXCEPTION '#{RECIPIENT_ERROR}: a Tax Practice recipient is billed only on a Tax Practice invoice'
            USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
      END;
      $$;

      CREATE OR REPLACE TRIGGER #{RECIPIENT_TRIGGER_NAME}
        BEFORE INSERT OR UPDATE OF invoice_recipient_id, tax_practice_origin ON invoices
        FOR EACH ROW EXECUTE FUNCTION #{RECIPIENT_FUNCTION_NAME}();

      CREATE OR REPLACE FUNCTION #{LINK_FUNCTION_NAME}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      BEGIN
        IF NEW.linked_invoice_id IS NOT NULL AND NOT EXISTS (
          SELECT 1 FROM #{target}.invoices i
          WHERE i.id = NEW.linked_invoice_id AND i.organization_id = NEW.organization_id AND i.tax_practice_origin
        ) THEN
          RAISE EXCEPTION '#{LINK_ERROR}: a tax return links only to a Tax Practice invoice of its organization'
            USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
      END;
      $$;

      CREATE OR REPLACE TRIGGER #{LINK_TRIGGER_NAME}
        BEFORE INSERT OR UPDATE OF linked_invoice_id ON tax_returns
        FOR EACH ROW EXECUTE FUNCTION #{LINK_FUNCTION_NAME}();
    SQL
  end

  def self.drop_sql(schema)
    target = PG::Connection.quote_ident(schema)
    [
      "DROP TRIGGER IF EXISTS #{LINK_TRIGGER_NAME} ON #{target}.tax_returns;",
      "DROP FUNCTION IF EXISTS #{target}.#{LINK_FUNCTION_NAME}();",
      "DROP TRIGGER IF EXISTS #{RECIPIENT_TRIGGER_NAME} ON #{target}.invoices;",
      "DROP FUNCTION IF EXISTS #{target}.#{RECIPIENT_FUNCTION_NAME}();",
      *AUTOMATION_TABLES.map { |table| "DROP TRIGGER IF EXISTS #{automation_trigger_name(table)} ON #{target}.#{table};" },
      "DROP FUNCTION IF EXISTS #{target}.#{AUTOMATION_FUNCTION_NAME}();",
      *TAGGED_TABLES.map { |table| "DROP TRIGGER IF EXISTS #{origin_trigger_name(table)} ON #{target}.#{table};" },
      "DROP FUNCTION IF EXISTS #{target}.#{ORIGIN_FUNCTION_NAME}();"
    ].join("\n")
  end
end
