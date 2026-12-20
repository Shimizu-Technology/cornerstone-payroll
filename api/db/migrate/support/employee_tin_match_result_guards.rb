# frozen_string_literal: true

# IRS TIN Matching results (onboarding spec v5 §8.1). A result is evidence that
# staff checked one name and taxpayer ID pair with the IRS on a given day, so
# rows are append-only: a newer check adds a row, and the newest row for the
# worker's current name and TIN counts. Nothing is updated or deleted, and a
# rollback refuses to drop a table that holds any result.
module EmployeeTinMatchResultGuards
  TABLE = "employee_tin_match_results"
  FUNCTIONS = %w[prevent_employee_tin_match_result_mutation].freeze

  # Runs before any destructive step of a rollback. Expects the caller's
  # lock_timeout and row_security = off.
  def self.refuse_retained_results!(connection)
    return unless connection.table_exists?(TABLE)

    connection.execute("LOCK TABLE #{TABLE} IN ACCESS EXCLUSIVE MODE")
    return unless connection.select_value("SELECT EXISTS (SELECT 1 FROM #{TABLE})")

    raise ActiveRecord::IrreversibleMigration,
      "TIN match results must be retained. Roll back application code instead."
  end

  def self.schema_sql
    <<~SQL
      CREATE OR REPLACE FUNCTION prevent_employee_tin_match_result_mutation() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        RAISE EXCEPTION 'employee_tin_match_results are append-only; record a newer check instead'
          USING ERRCODE = 'integrity_constraint_violation';
      END;
      $$;

      DROP TRIGGER IF EXISTS employee_tin_match_results_append_only ON employee_tin_match_results;
      CREATE TRIGGER employee_tin_match_results_append_only
        BEFORE UPDATE OR DELETE ON employee_tin_match_results
        FOR EACH ROW EXECUTE FUNCTION prevent_employee_tin_match_result_mutation();

      DROP TRIGGER IF EXISTS employee_tin_match_results_no_truncate ON employee_tin_match_results;
      CREATE TRIGGER employee_tin_match_results_no_truncate
        BEFORE TRUNCATE ON employee_tin_match_results
        FOR EACH STATEMENT EXECUTE FUNCTION prevent_employee_tin_match_result_mutation();
    SQL
  end
end
