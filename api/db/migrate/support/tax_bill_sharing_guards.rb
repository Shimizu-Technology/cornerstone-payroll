# frozen_string_literal: true

require "pg"

# Database guards for payments recorded on a Tax return and for a client's
# request to share their profile (p2.57).
#
# - refuse_tax_organization_change (from TaxClientMasterGuards) pins
#   organization_id on both tables.
# - guard_tax_return_payment_change (BEFORE INSERT OR UPDATE OR DELETE on
#   tax_return_payments), in every scope: what was recorded never changes. A
#   mistake is removed (removed_at, once, never undone), and rows are never
#   deleted. A payment is never recorded on a return with a linked invoice,
#   where payments belong to the invoice.
# - refuse_tax_invoice_over_payments (BEFORE INSERT OR UPDATE OF
#   linked_invoice_id on tax_returns): the same rule from the other side, so
#   a payment is only ever counted in one place.
# - guard_tax_portal_share_request_change (BEFORE UPDATE OR DELETE on
#   tax_portal_share_requests): who the client named never changes; only its
#   status does, once, away from open. Rows are never deleted.
# - tax_portal_payment_instructions(): a narrow STABLE SECURITY DEFINER read
#   of one column, the practice's "how to pay" text, for a portal session's
#   own organization. A portal policy on tax_practice_settings would show the
#   whole row (retention, regions), so there is none.
# - payroll_app, where it exists, holds no DELETE on either table.
module TaxBillSharingGuards
  PAYMENTS = "tax_return_payments"
  SHARE_REQUESTS = "tax_portal_share_requests"
  TABLES = [ PAYMENTS, SHARE_REQUESTS ].freeze

  PAYMENT_FUNCTION_NAME = "guard_tax_return_payment_change"
  PAYMENT_TRIGGER_NAME = "#{PAYMENTS}_guarded".freeze
  INVOICE_FUNCTION_NAME = "refuse_tax_invoice_over_payments"
  INVOICE_TRIGGER_NAME = "tax_returns_one_payment_place"
  SHARE_FUNCTION_NAME = "guard_tax_portal_share_request_change"
  SHARE_TRIGGER_NAME = "#{SHARE_REQUESTS}_guarded".freeze
  FUNCTION_NAMES = [ PAYMENT_FUNCTION_NAME, INVOICE_FUNCTION_NAME, SHARE_FUNCTION_NAME ].freeze
  TRIGGER_FUNCTION_ATTRIBUTES = { security_definer: false, config: [ "search_path=pg_catalog, pg_temp" ] }.freeze

  INSTRUCTIONS_NAME = "tax_portal_payment_instructions"
  INSTRUCTIONS_SIGNATURE = "#{INSTRUCTIONS_NAME}()".freeze
  INSTRUCTIONS_ATTRIBUTES = {
    security_definer: true, config: [ "search_path=pg_catalog, pg_temp", "row_security=off" ]
  }.freeze

  PAYMENT_ERROR = "tax_return_payment_guarded"
  SHARE_ERROR = "tax_portal_share_request_guarded"

  # Everything but the removal columns (and updated_at).
  PAYMENT_TERMS = %w[
    id organization_id tax_client_id tax_return_id amount_cents received_on payment_method reference note request_key
    recorded_by_id created_at
  ].freeze
  REMOVAL_COLUMNS = %w[removed_at removed_by_id removal_reason].freeze
  # Everything but the status columns (and updated_at).
  SHARE_TERMS = %w[
    id organization_id tax_client_id tax_return_consent_id requested_by_link_id person_name email relationship created_at
  ].freeze

  def self.organization_trigger_name(table)
    "#{table}_organization_pinned"
  end

  def self.row(prefix, columns)
    "(#{columns.map { |column| "#{prefix}.#{column}" }.join(', ')})"
  end
  private_class_method :row

  def self.schema_sql(schema)
    target = PG::Connection.quote_ident(schema)
    [
      *TABLES.map { |table| pinned_sql(table) }, payment_sql(target), invoice_sql(target), share_sql,
      instructions_sql(target), grants_sql(target)
    ].join("\n")
  end

  def self.pinned_sql(table)
    <<~SQL
      CREATE OR REPLACE TRIGGER #{organization_trigger_name(table)}
        BEFORE UPDATE OF organization_id ON #{table}
        FOR EACH ROW EXECUTE FUNCTION #{TaxClientMasterGuards::ORGANIZATION_TRIGGER_FUNCTION_NAME}();
    SQL
  end

  def self.payment_sql(target)
    <<~SQL
      CREATE OR REPLACE FUNCTION #{PAYMENT_FUNCTION_NAME}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      BEGIN
        IF TG_OP = 'DELETE' THEN
          RAISE EXCEPTION '#{PAYMENT_ERROR}: a recorded payment is removed, never deleted'
            USING ERRCODE = 'insufficient_privilege';
        END IF;
        IF TG_OP = 'INSERT' THEN
          IF EXISTS (
            SELECT 1 FROM #{target}.tax_returns r
            WHERE r.id = NEW.tax_return_id AND r.organization_id = NEW.organization_id AND r.linked_invoice_id IS NOT NULL
          ) THEN
            RAISE EXCEPTION '#{PAYMENT_ERROR}: payments for this return are recorded on its invoice'
              USING ERRCODE = 'check_violation';
          END IF;
          RETURN NEW;
        END IF;
        IF #{row('NEW', PAYMENT_TERMS)} IS DISTINCT FROM #{row('OLD', PAYMENT_TERMS)} THEN
          RAISE EXCEPTION '#{PAYMENT_ERROR}: a recorded payment never changes; remove it and record it again'
            USING ERRCODE = 'insufficient_privilege';
        END IF;
        IF OLD.removed_at IS NOT NULL AND #{row('NEW', REMOVAL_COLUMNS)} IS DISTINCT FROM #{row('OLD', REMOVAL_COLUMNS)} THEN
          RAISE EXCEPTION '#{PAYMENT_ERROR}: a removed payment stays removed'
            USING ERRCODE = 'insufficient_privilege';
        END IF;
        RETURN NEW;
      END;
      $$;

      CREATE OR REPLACE TRIGGER #{PAYMENT_TRIGGER_NAME}
        BEFORE INSERT OR UPDATE OR DELETE ON #{PAYMENTS}
        FOR EACH ROW EXECUTE FUNCTION #{PAYMENT_FUNCTION_NAME}();
    SQL
  end

  def self.invoice_sql(target)
    <<~SQL
      CREATE OR REPLACE FUNCTION #{INVOICE_FUNCTION_NAME}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      BEGIN
        IF NEW.linked_invoice_id IS NOT NULL AND EXISTS (
          SELECT 1 FROM #{target}.#{PAYMENTS} p
          WHERE p.tax_return_id = NEW.id AND p.organization_id = NEW.organization_id AND p.removed_at IS NULL
        ) THEN
          RAISE EXCEPTION '#{PAYMENT_ERROR}: this return already has payments recorded on it'
            USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
      END;
      $$;

      CREATE OR REPLACE TRIGGER #{INVOICE_TRIGGER_NAME}
        BEFORE INSERT OR UPDATE OF linked_invoice_id ON tax_returns
        FOR EACH ROW EXECUTE FUNCTION #{INVOICE_FUNCTION_NAME}();
    SQL
  end

  def self.share_sql
    <<~SQL
      CREATE OR REPLACE FUNCTION #{SHARE_FUNCTION_NAME}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      BEGIN
        IF TG_OP = 'DELETE' THEN
          RAISE EXCEPTION '#{SHARE_ERROR}: a share request is closed, never deleted'
            USING ERRCODE = 'insufficient_privilege';
        END IF;
        IF #{row('NEW', SHARE_TERMS)} IS DISTINCT FROM #{row('OLD', SHARE_TERMS)} THEN
          RAISE EXCEPTION '#{SHARE_ERROR}: who the client named never changes'
            USING ERRCODE = 'insufficient_privilege';
        END IF;
        IF OLD.status <> 'open' AND (NEW.status, NEW.closed_at, NEW.closed_by_id, NEW.tax_client_account_link_id)
            IS DISTINCT FROM (OLD.status, OLD.closed_at, OLD.closed_by_id, OLD.tax_client_account_link_id) THEN
          RAISE EXCEPTION '#{SHARE_ERROR}: a closed share request stays closed'
            USING ERRCODE = 'insufficient_privilege';
        END IF;
        RETURN NEW;
      END;
      $$;

      CREATE OR REPLACE TRIGGER #{SHARE_TRIGGER_NAME}
        BEFORE UPDATE OR DELETE ON #{SHARE_REQUESTS}
        FOR EACH ROW EXECUTE FUNCTION #{SHARE_FUNCTION_NAME}();
    SQL
  end

  def self.instructions_sql(target)
    signature = "#{target}.#{INSTRUCTIONS_SIGNATURE}"
    <<~SQL
      CREATE OR REPLACE FUNCTION #{INSTRUCTIONS_NAME}()
      RETURNS text
      LANGUAGE sql
      STABLE
      SECURITY DEFINER
      SET search_path = pg_catalog, pg_temp
      SET row_security = off
      AS $$
        SELECT s.payment_instructions
        FROM #{target}.tax_practice_settings s
        WHERE #{target}.app_try_tax_scope() = 'portal'
          AND s.organization_id = #{target}.app_try_organization_id()
        LIMIT 1
      $$;

      REVOKE ALL ON FUNCTION #{signature} FROM PUBLIC;

      DO $tax_portal_payment_instructions_grants$
      BEGIN
        IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'payroll_app') THEN
          GRANT EXECUTE ON FUNCTION #{signature} TO payroll_app;
        END IF;
      END;
      $tax_portal_payment_instructions_grants$;
    SQL
  end

  def self.grants_sql(target)
    <<~SQL
      DO $tax_bill_sharing_grants$
      BEGIN
        IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'payroll_app') THEN
          #{TABLES.map { |table| "REVOKE DELETE ON TABLE #{target}.#{table} FROM payroll_app;" }.join("\n    ")}
        END IF;
      END;
      $tax_bill_sharing_grants$;
    SQL
  end

  def self.drop_sql(schema)
    target = PG::Connection.quote_ident(schema)
    [
      "DROP TRIGGER IF EXISTS #{INVOICE_TRIGGER_NAME} ON #{target}.tax_returns;",
      "DROP TRIGGER IF EXISTS #{PAYMENT_TRIGGER_NAME} ON #{target}.#{PAYMENTS};",
      "DROP TRIGGER IF EXISTS #{SHARE_TRIGGER_NAME} ON #{target}.#{SHARE_REQUESTS};",
      *TABLES.map { |table| "DROP TRIGGER IF EXISTS #{organization_trigger_name(table)} ON #{target}.#{table};" },
      *FUNCTION_NAMES.map { |name| "DROP FUNCTION IF EXISTS #{target}.#{name}();" },
      "DROP FUNCTION IF EXISTS #{target}.#{INSTRUCTIONS_SIGNATURE};"
    ].join("\n")
  end
end
