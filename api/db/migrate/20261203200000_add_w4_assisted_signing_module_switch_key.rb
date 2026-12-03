# frozen_string_literal: true

# W4-4b: allows the hr.w4_assisted_signing module key (Assisted in-person W-4
# signing, parent hr.w4_digital, off by default per client). The check
# constraint is added NOT VALID under a bounded lock timeout and validated in
# the companion migration. Rolling back fails while any hr.w4_assisted_signing
# history exists, because module activation history is retained.
class AddW4AssistedSigningModuleSwitchKey < ActiveRecord::Migration[8.1]
  CONSTRAINT = "company_module_switches_key_check"
  PREVIOUS_KEYS = %w[
    hr.checklists hr.checklists.client_view hr.i9_dates hr.new_hire_report hr.policies hr.credentials
    hr.final_pay_proof hr.w4_summary hr.w4_digital hr.pto_handoff payroll.remittance_estimates
    payroll.remittance_recording payroll.remittance_tax_dates payroll.remittance_client_view
    payroll.remittance_queue hr.signed_form_uploads hr.w9_digital
  ].freeze
  KEYS = (PREVIOUS_KEYS + %w[hr.w4_assisted_signing]).freeze

  def up
    replace_key_check(KEYS, validate: false)
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE company_module_switches IN ACCESS EXCLUSIVE MODE"
    if connection.select_value("SELECT EXISTS (SELECT 1 FROM company_module_switches WHERE key = 'hr.w4_assisted_signing')")
      raise ActiveRecord::IrreversibleMigration, "Assisted W-4 module history must be retained. Switch off Assisted W-4 signing and roll back the application code."
    end

    replace_key_check(PREVIOUS_KEYS, validate: true)
  end

  private

  def replace_key_check(keys, validate:)
    execute "SET LOCAL lock_timeout = '5s'"
    remove_check_constraint :company_module_switches, name: CONSTRAINT
    add_check_constraint :company_module_switches,
      "key IN (#{keys.map { |key| connection.quote(key) }.join(', ')})",
      name: CONSTRAINT,
      validate: validate
  end
end
