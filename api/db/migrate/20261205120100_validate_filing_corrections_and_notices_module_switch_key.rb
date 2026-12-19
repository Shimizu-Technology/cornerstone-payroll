# frozen_string_literal: true

# M4.5 p1.01 companion migration: validates the staged check constraint before
# dropping the previous validated constraint and renaming the validated staged
# constraint to the canonical company_module_switches_key_check name.
# Rolling back fails while any payroll.filing_corrections_and_notices history
# exists; once feature data exists, roll back at the application layer.
class ValidateFilingCorrectionsAndNoticesModuleSwitchKey < ActiveRecord::Migration[8.1]
  CANONICAL_CONSTRAINT = "company_module_switches_key_check"
  STAGED_CONSTRAINT = "company_module_switches_key_check_m45_p1"
  PREVIOUS_KEYS = %w[
    hr.checklists hr.checklists.client_view hr.i9_dates hr.new_hire_report hr.policies hr.credentials
    hr.final_pay_proof hr.w4_summary hr.w4_digital hr.pto_handoff payroll.remittance_estimates
    payroll.remittance_recording payroll.remittance_tax_dates payroll.remittance_client_view
    payroll.remittance_queue hr.signed_form_uploads hr.w9_digital hr.w4_assisted_signing
  ].freeze

  def up
    validate_check_constraint :company_module_switches, name: STAGED_CONSTRAINT
    execute "SET LOCAL lock_timeout = '5s'"
    remove_check_constraint :company_module_switches, name: CANONICAL_CONSTRAINT
    execute <<~SQL
      ALTER TABLE company_module_switches
      RENAME CONSTRAINT #{connection.quote_column_name(STAGED_CONSTRAINT)}
      TO #{connection.quote_column_name(CANONICAL_CONSTRAINT)}
    SQL
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE company_module_switches IN ACCESS EXCLUSIVE MODE"
    if connection.select_value("SELECT EXISTS (SELECT 1 FROM company_module_switches WHERE key = 'payroll.filing_corrections_and_notices')")
      raise ActiveRecord::IrreversibleMigration,
        "Corrected filings, notices & commit receipts module history must be retained. Switch it off and roll back the application code."
    end

    execute <<~SQL
      ALTER TABLE company_module_switches
      RENAME CONSTRAINT #{connection.quote_column_name(CANONICAL_CONSTRAINT)}
      TO #{connection.quote_column_name(STAGED_CONSTRAINT)}
    SQL
    add_check_constraint :company_module_switches,
      "key IN (#{PREVIOUS_KEYS.map { |key| connection.quote(key) }.join(', ')})",
      name: CANONICAL_CONSTRAINT,
      validate: true
  end
end
