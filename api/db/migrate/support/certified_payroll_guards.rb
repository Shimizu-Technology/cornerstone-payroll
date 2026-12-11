# frozen_string_literal: true

# Certified payroll (docs/certified-payroll/BUILD_PLAN.md §1.2).
#
# certified_payroll_rule_sets (CP-0.2) is append-only: a change to a regime's
# statutory parameters is a new version, never an edit, because frozen
# calculation lines record the version they used. The only change allowed
# after insert is closing an open-ended version once (effective_to from NULL
# to a date), so the next version can start the day after. Rows are never
# deleted or truncated.
module CertifiedPayrollGuards
  def self.schema_sql
    <<~SQL
      CREATE OR REPLACE FUNCTION protect_certified_payroll_rule_sets()
      RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF TG_OP = 'UPDATE' AND OLD.effective_to IS NULL AND NEW.effective_to IS NOT NULL
          AND NEW.id = OLD.id AND NEW.regime_key = OLD.regime_key AND NEW.version = OLD.version
          AND NEW.effective_from = OLD.effective_from AND NEW.params = OLD.params
          AND NEW.source_citations = OLD.source_citations AND NEW.review_refs = OLD.review_refs
          AND NEW.approved_by_id IS NOT DISTINCT FROM OLD.approved_by_id AND NEW.approved_at = OLD.approved_at
          AND NEW.created_at = OLD.created_at THEN
          RETURN NEW;
        END IF;
        RAISE EXCEPTION 'certified_payroll_rule_sets are append-only; add a new version instead'
          USING ERRCODE = 'check_violation';
      END;
      $$;

      DROP TRIGGER IF EXISTS certified_payroll_rule_sets_append_only ON certified_payroll_rule_sets;
      CREATE TRIGGER certified_payroll_rule_sets_append_only
        BEFORE UPDATE OR DELETE ON certified_payroll_rule_sets
        FOR EACH ROW EXECUTE FUNCTION protect_certified_payroll_rule_sets();

      DROP TRIGGER IF EXISTS certified_payroll_rule_sets_no_truncate ON certified_payroll_rule_sets;
      CREATE TRIGGER certified_payroll_rule_sets_no_truncate
        BEFORE TRUNCATE ON certified_payroll_rule_sets
        FOR EACH STATEMENT EXECUTE FUNCTION protect_certified_payroll_rule_sets();
    SQL
  end

  def self.drop_sql
    <<~SQL
      DROP FUNCTION IF EXISTS protect_certified_payroll_rule_sets();
    SQL
  end
end
