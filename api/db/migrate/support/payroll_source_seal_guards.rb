# frozen_string_literal: true

module PayrollSourceSealGuards
  def self.schema_sql
    <<~SQL
      CREATE OR REPLACE FUNCTION prevent_payroll_source_seal_mutation() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        RAISE EXCEPTION 'Payroll approval source evidence, late-correction dispositions and deliveries are append-only'
          USING ERRCODE = 'check_violation';
      END;
      $$;

      DROP TRIGGER IF EXISTS payroll_source_seals_append_only ON payroll_source_seals;
      CREATE TRIGGER payroll_source_seals_append_only
        BEFORE UPDATE OR DELETE ON payroll_source_seals
        FOR EACH ROW EXECUTE FUNCTION prevent_payroll_source_seal_mutation();

      DROP TRIGGER IF EXISTS payroll_source_seals_no_truncate ON payroll_source_seals;
      CREATE TRIGGER payroll_source_seals_no_truncate
        BEFORE TRUNCATE ON payroll_source_seals
        FOR EACH STATEMENT EXECUTE FUNCTION prevent_payroll_source_seal_mutation();

      DROP TRIGGER IF EXISTS payroll_late_correction_dispositions_append_only ON payroll_late_correction_dispositions;
      CREATE TRIGGER payroll_late_correction_dispositions_append_only
        BEFORE UPDATE OR DELETE ON payroll_late_correction_dispositions
        FOR EACH ROW EXECUTE FUNCTION prevent_payroll_source_seal_mutation();

      DROP TRIGGER IF EXISTS payroll_late_correction_dispositions_no_truncate ON payroll_late_correction_dispositions;
      CREATE TRIGGER payroll_late_correction_dispositions_no_truncate
        BEFORE TRUNCATE ON payroll_late_correction_dispositions
        FOR EACH STATEMENT EXECUTE FUNCTION prevent_payroll_source_seal_mutation();

      DROP TRIGGER IF EXISTS payroll_late_correction_deliveries_append_only ON payroll_late_correction_deliveries;
      CREATE TRIGGER payroll_late_correction_deliveries_append_only
        BEFORE UPDATE OR DELETE ON payroll_late_correction_deliveries
        FOR EACH ROW EXECUTE FUNCTION prevent_payroll_source_seal_mutation();

      DROP TRIGGER IF EXISTS payroll_late_correction_deliveries_no_truncate ON payroll_late_correction_deliveries;
      CREATE TRIGGER payroll_late_correction_deliveries_no_truncate
        BEFORE TRUNCATE ON payroll_late_correction_deliveries
        FOR EACH STATEMENT EXECUTE FUNCTION prevent_payroll_source_seal_mutation();
    SQL
  end
end
