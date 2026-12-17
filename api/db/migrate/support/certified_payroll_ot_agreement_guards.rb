# frozen_string_literal: true

# Certified payroll CP-1.3b (docs/certified-payroll/CALCULATION_DESIGN.md
# §11.4): an overtime agreement that a frozen certified line used (its run is
# approved or committed) can't be deleted, and only its note can change. Lines
# on a draft or calculated run store the agreement's id and facts instead, so
# FinalGate finds them stale when the agreement changes.
module CertifiedPayrollOtAgreementGuards
  FUNCTION_NAME = "protect_certified_payroll_used_ot_agreements"
  TRIGGER_NAME = "certified_payroll_ot_agreements_used"

  def self.schema_sql
    <<~SQL
      CREATE OR REPLACE FUNCTION #{FUNCTION_NAME}() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF TG_OP = 'UPDATE' AND
           (NEW.id, NEW.company_id, NEW.employee_id, NEW.agreed_on, NEW.effective_on, NEW.ends_on, NEW.document_storage_key,
            NEW.recorded_by_user_id, NEW.created_at)
           IS NOT DISTINCT FROM
           (OLD.id, OLD.company_id, OLD.employee_id, OLD.agreed_on, OLD.effective_on, OLD.ends_on, OLD.document_storage_key,
            OLD.recorded_by_user_id, OLD.created_at) THEN
          RETURN NEW;
        END IF;

        IF EXISTS (
          SELECT 1 FROM payroll_item_certified_lines l
          JOIN pay_periods pp ON pp.id = l.pay_period_id AND pp.company_id = l.company_id
          WHERE l.ot_agreement_id = OLD.id AND l.company_id = OLD.company_id
            AND (pp.status NOT IN ('draft', 'calculated') OR pp.committed_at IS NOT NULL)
        ) THEN
          RAISE EXCEPTION 'certified_agreement_frozen: this overtime agreement was used on an approved payroll, so only its note can change'
            USING ERRCODE = 'check_violation';
        END IF;

        IF TG_OP = 'DELETE' THEN
          RETURN OLD;
        END IF;
        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS #{TRIGGER_NAME} ON certified_payroll_ot_agreements;
      CREATE TRIGGER #{TRIGGER_NAME}
        BEFORE UPDATE OR DELETE ON certified_payroll_ot_agreements
        FOR EACH ROW EXECUTE FUNCTION #{FUNCTION_NAME}();
    SQL
  end

  def self.drop_sql
    <<~SQL
      DROP TRIGGER IF EXISTS #{TRIGGER_NAME} ON certified_payroll_ot_agreements;
      DROP FUNCTION IF EXISTS #{FUNCTION_NAME}();
    SQL
  end
end
