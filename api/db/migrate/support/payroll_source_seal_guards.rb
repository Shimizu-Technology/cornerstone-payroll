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

  # W-F PR 2: a release confirmation is a person's statement after commit. It
  # may only be written for a committed run that has no commit seal, so it can
  # never stand beside the proof of what commit saw.
  CONFIRMATION_FUNCTION_NAME = "guard_payroll_source_release_confirmation"

  def self.confirmation_schema_sql
    <<~SQL
      CREATE OR REPLACE FUNCTION guard_payroll_source_release_confirmation() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF NEW.stage = 'release_confirmation' THEN
          IF NOT EXISTS (
            SELECT 1 FROM pay_periods
            WHERE id = NEW.pay_period_id AND company_id = NEW.company_id AND status = 'committed'
          ) THEN
            RAISE EXCEPTION 'A payroll time confirmation needs a committed payroll'
              USING ERRCODE = 'check_violation';
          END IF;
          IF EXISTS (
            SELECT 1 FROM payroll_source_seals
            WHERE pay_period_id = NEW.pay_period_id AND company_id = NEW.company_id AND stage = 'commit'
          ) THEN
            RAISE EXCEPTION 'A payroll with a commit time record cannot be confirmed'
              USING ERRCODE = 'check_violation';
          END IF;
        END IF;
        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS payroll_source_seals_confirmation_guard ON payroll_source_seals;
      CREATE TRIGGER payroll_source_seals_confirmation_guard
        BEFORE INSERT ON payroll_source_seals
        FOR EACH ROW EXECUTE FUNCTION guard_payroll_source_release_confirmation();
    SQL
  end
end
