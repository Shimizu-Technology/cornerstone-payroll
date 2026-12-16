# frozen_string_literal: true

# Converted historical statements and payroll obligations (p3.14, #887).
# Evidence derived from an external workforce snapshot is read-only historical
# provenance: it never grants payment authority, never deletes/truncates, and
# never overwrites an originally recorded source checksum.
module ExternalWorkforceStatementObligationGuards
  IMPORT_TABLE = "external_workforce_statement_imports"
  STATEMENT_RECORD_TABLE = "external_workforce_statement_records"
  OBLIGATION_TABLE = "external_workforce_payroll_obligations"
  TABLES = [ OBLIGATION_TABLE, STATEMENT_RECORD_TABLE, IMPORT_TABLE ].freeze

  def self.refuse_retained_evidence!(connection, tables = TABLES)
    present = tables.select { |table| connection.table_exists?(table) }
    return if present.empty?

    connection.execute("LOCK TABLE #{present.join(', ')} IN ACCESS EXCLUSIVE MODE")
    retained = present.any? { |table| connection.select_value("SELECT EXISTS (SELECT 1 FROM #{table})") }
    return unless retained

    raise ActiveRecord::IrreversibleMigration,
      "External workforce statement and obligation evidence must be retained. Roll back application code instead."
  end

  def self.schema_sql
    <<~SQL
      CREATE OR REPLACE FUNCTION protect_external_workforce_statement_imports() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        RAISE EXCEPTION 'External workforce statement import manifests are append-only evidence'
          USING ERRCODE = 'check_violation';
      END;
      $$;

      DROP TRIGGER IF EXISTS external_workforce_statement_imports_append_only ON external_workforce_statement_imports;
      CREATE TRIGGER external_workforce_statement_imports_append_only
        BEFORE UPDATE OR DELETE ON external_workforce_statement_imports
        FOR EACH ROW EXECUTE FUNCTION protect_external_workforce_statement_imports();

      DROP TRIGGER IF EXISTS external_workforce_statement_imports_no_truncate ON external_workforce_statement_imports;
      CREATE TRIGGER external_workforce_statement_imports_no_truncate
        BEFORE TRUNCATE ON external_workforce_statement_imports
        FOR EACH STATEMENT EXECUTE FUNCTION protect_external_workforce_statement_imports();

      CREATE OR REPLACE FUNCTION protect_external_workforce_statement_records() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
          RAISE EXCEPTION 'External workforce statement records are retained evidence and cannot be deleted'
            USING ERRCODE = 'check_violation';
        END IF;

        IF (NEW.id, NEW.company_id, NEW.source_system, NEW.record_kind, NEW.source_record_type,
            NEW.source_record_id, NEW.original_checksum, NEW.payment_authority, NEW.read_only_evidence, NEW.created_at)
           IS DISTINCT FROM
           (OLD.id, OLD.company_id, OLD.source_system, OLD.record_kind, OLD.source_record_type,
            OLD.source_record_id, OLD.original_checksum, OLD.payment_authority, OLD.read_only_evidence, OLD.created_at) THEN
          RAISE EXCEPTION 'External workforce statement record identity, original checksum and non-payable provenance are immutable'
            USING ERRCODE = 'check_violation';
        END IF;

        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS external_workforce_statement_records_lifecycle ON external_workforce_statement_records;
      CREATE TRIGGER external_workforce_statement_records_lifecycle
        BEFORE UPDATE OR DELETE ON external_workforce_statement_records
        FOR EACH ROW EXECUTE FUNCTION protect_external_workforce_statement_records();

      DROP TRIGGER IF EXISTS external_workforce_statement_records_no_truncate ON external_workforce_statement_records;
      CREATE TRIGGER external_workforce_statement_records_no_truncate
        BEFORE TRUNCATE ON external_workforce_statement_records
        FOR EACH STATEMENT EXECUTE FUNCTION protect_external_workforce_statement_records();

      CREATE OR REPLACE FUNCTION protect_external_workforce_payroll_obligations() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
          RAISE EXCEPTION 'External workforce payroll obligations are retained evidence and cannot be deleted'
            USING ERRCODE = 'check_violation';
        END IF;

        IF (NEW.id, NEW.company_id, NEW.source_system, NEW.source_record_type,
            NEW.source_record_id, NEW.original_checksum, NEW.payment_authority, NEW.read_only_evidence, NEW.created_at)
           IS DISTINCT FROM
           (OLD.id, OLD.company_id, OLD.source_system, OLD.source_record_type,
            OLD.source_record_id, OLD.original_checksum, OLD.payment_authority, OLD.read_only_evidence, OLD.created_at) THEN
          RAISE EXCEPTION 'External workforce payroll obligation identity, original checksum and non-payable provenance are immutable'
            USING ERRCODE = 'check_violation';
        END IF;

        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS external_workforce_payroll_obligations_lifecycle ON external_workforce_payroll_obligations;
      CREATE TRIGGER external_workforce_payroll_obligations_lifecycle
        BEFORE UPDATE OR DELETE ON external_workforce_payroll_obligations
        FOR EACH ROW EXECUTE FUNCTION protect_external_workforce_payroll_obligations();

      DROP TRIGGER IF EXISTS external_workforce_payroll_obligations_no_truncate ON external_workforce_payroll_obligations;
      CREATE TRIGGER external_workforce_payroll_obligations_no_truncate
        BEFORE TRUNCATE ON external_workforce_payroll_obligations
        FOR EACH STATEMENT EXECUTE FUNCTION protect_external_workforce_payroll_obligations();
    SQL
  end
end
