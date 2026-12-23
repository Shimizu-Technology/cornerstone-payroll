# frozen_string_literal: true

# Keeps employee_documents inserts from the app before 20261222170000
# working. That app saves a W-2GU copy with tax_year and no tax_form, which
# the employee_documents_tax_form check would refuse. It can still be
# running during the rolling deploy, or again after an app rollback that
# keeps the migrated schema. A BEFORE INSERT trigger fills tax_form = 'w2gu'
# on such a row, the only tax form that app knows. Pay stubs (tax_year
# NULL) keep tax_form NULL, so a column default can't do this.
#
# The trigger only fills a missing value. It never changes a form the app
# sets, and the check still refuses anything else. Installed by the
# migration and on every schema load through DatabaseIntegrity.snapshot_sql.
module EmployeeDocumentTaxFormGuards
  TABLE = "employee_documents"
  FUNCTION_NAME = "default_employee_document_tax_form"
  TRIGGER_NAME = "employee_documents_default_tax_form"
  FUNCTION_ATTRIBUTES = { security_definer: false, config: [ "search_path=pg_catalog, pg_temp" ] }.freeze

  def self.schema_sql
    <<~SQL
      CREATE OR REPLACE FUNCTION #{FUNCTION_NAME}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      BEGIN
        IF NEW.tax_year IS NOT NULL AND NEW.tax_form IS NULL THEN
          NEW.tax_form := 'w2gu';
        END IF;
        RETURN NEW;
      END;
      $$;

      CREATE OR REPLACE TRIGGER #{TRIGGER_NAME}
        BEFORE INSERT ON #{TABLE}
        FOR EACH ROW EXECUTE FUNCTION #{FUNCTION_NAME}();
    SQL
  end

  def self.drop_sql
    <<~SQL
      DROP TRIGGER IF EXISTS #{TRIGGER_NAME} ON #{TABLE};
      DROP FUNCTION IF EXISTS #{FUNCTION_NAME}();
    SQL
  end
end
