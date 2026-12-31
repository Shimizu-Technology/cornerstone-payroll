# frozen_string_literal: true

require "pg"

# Database guards for the IRS §7216 consent engine (#974).
#
# - refuse_tax_organization_change (from TaxClientMasterGuards) pins
#   organization_id. The composite (tax_client_id, organization_id),
#   (tax_return_id, organization_id), (tax_return_id, tax_client_id,
#   organization_id) and (signature_evidence_document_id, tax_client_id,
#   organization_id) foreign keys keep a consent on its own organization's
#   client, that client's return and that client's signed document.
# - guard_tax_return_consent_change (BEFORE INSERT OR UPDATE OR DELETE on
#   tax_return_consents), in every scope including the Tax system scope: a
#   consent's legal terms never change once recorded, revocation is the only
#   update, it is set once and never undone, and rows are never deleted. A
#   staff-entered consent's signed document must be a clean, undeleted vault
#   file of the same client, locked FOR NO KEY UPDATE until the consent
#   commits, and backs consents of one kind only (Use or Disclosure, never
#   both). Outside the Tax system scope a consent is recorded unrevoked, never
#   signed in the future, and an e-signed consent only from the taxpayer
#   portal.
# - require_tax_consent_for_payroll_link (BEFORE INSERT OR UPDATE OF
#   client_type, linked_company_id on tax_clients): in every scope only a
#   business client links to a Payroll company; outside the Tax system scope,
#   only while it holds an active, unexpired, unrevoked payroll_entity_link
#   Use consent.
# - protect_tax_consent_evidence_document (BEFORE UPDATE OF deleted_at on
#   tax_return_documents): a vault file that is a consent's signed document is
#   never deleted, so the evidence outlives the consent.
# - payroll_app, where it exists, holds no DELETE on tax_return_consents.
# - With include_rendered_text (p3.04, #985): rendered_disclosure_text, the
#   portal e-signed text the taxpayer saw, is one of the immutable terms, and
#   on INSERT its SHA-256 must equal disclosure_text_sha256.
# - With include_paper_on_file (p2.57): paper_on_file, a staff consent whose
#   signed paper is in the firm's own file instead of the vault, is one of
#   the immutable terms, and outside the Tax system scope only staff record
#   it: a portal session never vouches for the firm's own file.
module TaxReturnConsentGuards
  TABLE = "tax_return_consents"
  TABLES = [ TABLE ].freeze

  GUARD_FUNCTION_NAME = "guard_tax_return_consent_change"
  GUARD_TRIGGER_NAME = "tax_return_consents_guarded"
  LINK_FUNCTION_NAME = "require_tax_consent_for_payroll_link"
  LINK_TRIGGER_NAME = "tax_clients_payroll_link_consented"
  EVIDENCE_FUNCTION_NAME = "protect_tax_consent_evidence_document"
  EVIDENCE_TRIGGER_NAME = "tax_return_documents_consent_evidence_kept"
  FUNCTION_NAMES = [ GUARD_FUNCTION_NAME, LINK_FUNCTION_NAME, EVIDENCE_FUNCTION_NAME ].freeze
  TRIGGER_FUNCTION_ATTRIBUTES = { security_definer: false, config: [ "search_path=pg_catalog, pg_temp" ] }.freeze

  GUARD_ERROR = "tax_return_consent_guarded"
  LINK_ERROR = "tax_payroll_link_requires_consent"
  EVIDENCE_ERROR = "tax_consent_evidence_kept"
  EVIDENCE_KIND_ERROR = "tax_consent_evidence_kind_conflict"

  PAYROLL_ENTITY_LINK = "payroll_entity_link"
  # Everything but the revocation columns (and updated_at).
  TERM_COLUMNS = %w[
    id organization_id tax_client_id tax_return_id tax_year consent_kind purpose_key recipient_name disclosure_version
    disclosure_text_sha256 signature_method signer_name signer_user_id signer_ip_hash signer_user_agent
    signature_evidence_document_id granted_at expires_at copy_delivered_at copy_delivery_channel created_by_id created_at
  ].freeze
  REVOCATION_COLUMNS = %w[revoked_at revoked_by_id revocation_reason].freeze
  RENDERED_TEXT_COLUMN = "rendered_disclosure_text"
  PAPER_COLUMN = "paper_on_file"

  def self.organization_trigger_name(table = TABLE)
    "#{table}_organization_pinned"
  end

  def self.schema_sql(schema, include_rendered_text: false, include_paper_on_file: false)
    target = PG::Connection.quote_ident(schema)
    tax_system = "COALESCE(current_setting('app.rls_mode', true), '') = 'tax_system' " \
      "AND #{target}.app_try_tax_scope() IS NOT DISTINCT FROM 'system'"
    term_columns = TERM_COLUMNS + [ (RENDERED_TEXT_COLUMN if include_rendered_text), (PAPER_COLUMN if include_paper_on_file) ].compact
    terms = ->(row) { "(#{term_columns.map { |column| "#{row}.#{column}" }.join(', ')})" }
    rendered_text_check = <<~SQL.strip.gsub("\n", "\n    ") if include_rendered_text
      IF NEW.#{RENDERED_TEXT_COLUMN} IS NOT NULL
          AND encode(sha256(convert_to(NEW.#{RENDERED_TEXT_COLUMN}, 'UTF8')), 'hex') <> NEW.disclosure_text_sha256 THEN
        RAISE EXCEPTION '#{GUARD_ERROR}: the signed text must match its SHA-256'
          USING ERRCODE = 'check_violation';
      END IF;
    SQL
    paper_check = <<~SQL.strip.gsub("\n", "\n        ") if include_paper_on_file
      IF NEW.#{PAPER_COLUMN} AND #{target}.app_try_tax_scope() IS DISTINCT FROM 'staff' THEN
        RAISE EXCEPTION '#{GUARD_ERROR}: only staff say a signed paper is in the firm''s file'
          USING ERRCODE = 'insufficient_privilege';
      END IF;
    SQL
    revocation = ->(row) { "(#{REVOCATION_COLUMNS.map { |column| "#{row}.#{column}" }.join(', ')})" }
    <<~SQL
      CREATE OR REPLACE TRIGGER #{organization_trigger_name}
        BEFORE UPDATE OF organization_id ON #{TABLE}
        FOR EACH ROW EXECUTE FUNCTION #{TaxClientMasterGuards::ORGANIZATION_TRIGGER_FUNCTION_NAME}();

      CREATE OR REPLACE FUNCTION #{GUARD_FUNCTION_NAME}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      BEGIN
        IF TG_OP = 'DELETE' THEN
          RAISE EXCEPTION '#{GUARD_ERROR}: §7216 consents are revoked, never deleted'
            USING ERRCODE = 'insufficient_privilege';
        END IF;

        IF TG_OP = 'INSERT' THEN
          #{rendered_text_check}
          IF NEW.signature_evidence_document_id IS NOT NULL THEN
            -- FOR NO KEY UPDATE serializes consents citing one document and
            -- waits out a concurrent delete's FOR UPDATE, yet never blocks
            -- the foreign key's FOR KEY SHARE.
            PERFORM 1 FROM #{target}.tax_return_documents d
            WHERE d.id = NEW.signature_evidence_document_id AND d.organization_id = NEW.organization_id
              AND d.tax_client_id = NEW.tax_client_id AND d.scan_status = 'clean' AND d.deleted_at IS NULL
            FOR NO KEY UPDATE;
            IF NOT FOUND THEN
              RAISE EXCEPTION '#{GUARD_ERROR}: the signed document must be a clean, undeleted vault file of the same client'
                USING ERRCODE = 'check_violation';
            END IF;
            IF EXISTS (
              SELECT 1 FROM #{target}.tax_return_consents c
              WHERE c.signature_evidence_document_id = NEW.signature_evidence_document_id AND c.consent_kind <> NEW.consent_kind
            ) THEN
              RAISE EXCEPTION '#{EVIDENCE_KIND_ERROR}: one signed document backs Use or Disclosure consents, never both'
                USING ERRCODE = 'check_violation';
            END IF;
          END IF;
          IF NOT (#{tax_system}) THEN
            IF NEW.revoked_at IS NOT NULL OR NEW.revoked_by_id IS NOT NULL OR NEW.revocation_reason IS NOT NULL THEN
              RAISE EXCEPTION '#{GUARD_ERROR}: a consent is recorded unrevoked'
                USING ERRCODE = 'insufficient_privilege';
            END IF;
            IF NEW.signature_method = 'portal_esign' AND #{target}.app_try_tax_scope() IS DISTINCT FROM 'portal' THEN
              RAISE EXCEPTION '#{GUARD_ERROR}: only the taxpayer portal records an e-signed consent'
                USING ERRCODE = 'insufficient_privilege';
            END IF;
            #{paper_check}
            IF NEW.granted_at > clock_timestamp() + interval '5 minutes' THEN
              RAISE EXCEPTION '#{GUARD_ERROR}: a consent cannot be signed in the future'
                USING ERRCODE = 'check_violation';
            END IF;
          END IF;
          RETURN NEW;
        END IF;

        IF #{terms.call('NEW')} IS DISTINCT FROM #{terms.call('OLD')} THEN
          RAISE EXCEPTION '#{GUARD_ERROR}: a consent''s terms never change; only revocation is recorded'
            USING ERRCODE = 'insufficient_privilege';
        END IF;
        IF OLD.revoked_at IS NOT NULL AND #{revocation.call('NEW')} IS DISTINCT FROM #{revocation.call('OLD')} THEN
          RAISE EXCEPTION '#{GUARD_ERROR}: a revoked consent stays revoked'
            USING ERRCODE = 'insufficient_privilege';
        END IF;
        RETURN NEW;
      END;
      $$;

      CREATE OR REPLACE TRIGGER #{GUARD_TRIGGER_NAME}
        BEFORE INSERT OR UPDATE OR DELETE ON #{TABLE}
        FOR EACH ROW EXECUTE FUNCTION #{GUARD_FUNCTION_NAME}();

      CREATE OR REPLACE FUNCTION #{LINK_FUNCTION_NAME}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      BEGIN
        IF NEW.linked_company_id IS NULL THEN
          RETURN NEW;
        END IF;
        IF NEW.client_type IS DISTINCT FROM 'business' THEN
          RAISE EXCEPTION '#{LINK_ERROR}: only a business tax client links to a Payroll company'
            USING ERRCODE = 'check_violation';
        END IF;
        IF (#{tax_system}) THEN
          RETURN NEW;
        END IF;
        IF TG_OP = 'UPDATE' AND NEW.linked_company_id IS NOT DISTINCT FROM OLD.linked_company_id THEN
          RETURN NEW;
        END IF;
        IF TG_OP = 'INSERT' OR NOT EXISTS (
          SELECT 1 FROM #{target}.tax_return_consents c
          WHERE c.organization_id = NEW.organization_id AND c.tax_client_id = NEW.id
            AND c.consent_kind = 'use' AND c.purpose_key = '#{PAYROLL_ENTITY_LINK}'
            AND c.revoked_at IS NULL AND c.expires_at > clock_timestamp()
        ) THEN
          RAISE EXCEPTION '#{LINK_ERROR}: an active payroll_entity_link Use consent is required'
            USING ERRCODE = 'insufficient_privilege';
        END IF;
        RETURN NEW;
      END;
      $$;

      CREATE OR REPLACE TRIGGER #{LINK_TRIGGER_NAME}
        BEFORE INSERT OR UPDATE OF client_type, linked_company_id ON tax_clients
        FOR EACH ROW EXECUTE FUNCTION #{LINK_FUNCTION_NAME}();

      CREATE OR REPLACE FUNCTION #{EVIDENCE_FUNCTION_NAME}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      BEGIN
        IF NEW.deleted_at IS NOT NULL AND OLD.deleted_at IS NULL AND EXISTS (
          SELECT 1 FROM #{target}.tax_return_consents c
          WHERE c.signature_evidence_document_id = NEW.id AND c.organization_id = NEW.organization_id
        ) THEN
          RAISE EXCEPTION '#{EVIDENCE_ERROR}: a §7216 consent''s signed document is never deleted'
            USING ERRCODE = 'insufficient_privilege';
        END IF;
        RETURN NEW;
      END;
      $$;

      CREATE OR REPLACE TRIGGER #{EVIDENCE_TRIGGER_NAME}
        BEFORE UPDATE OF deleted_at ON tax_return_documents
        FOR EACH ROW EXECUTE FUNCTION #{EVIDENCE_FUNCTION_NAME}();

      DO $tax_return_consent_grants$
      BEGIN
        IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'payroll_app') THEN
          REVOKE DELETE ON TABLE #{target}.#{TABLE} FROM payroll_app;
        END IF;
      END;
      $tax_return_consent_grants$;
    SQL
  end

  def self.drop_sql(schema)
    target = PG::Connection.quote_ident(schema)
    [
      "DROP TRIGGER IF EXISTS #{EVIDENCE_TRIGGER_NAME} ON #{target}.tax_return_documents;",
      "DROP FUNCTION IF EXISTS #{target}.#{EVIDENCE_FUNCTION_NAME}();",
      "DROP TRIGGER IF EXISTS #{LINK_TRIGGER_NAME} ON #{target}.tax_clients;",
      "DROP FUNCTION IF EXISTS #{target}.#{LINK_FUNCTION_NAME}();",
      "DROP TRIGGER IF EXISTS #{GUARD_TRIGGER_NAME} ON #{target}.#{TABLE};",
      "DROP TRIGGER IF EXISTS #{organization_trigger_name} ON #{target}.#{TABLE};",
      "DROP FUNCTION IF EXISTS #{target}.#{GUARD_FUNCTION_NAME}();"
    ].join("\n")
  end
end
