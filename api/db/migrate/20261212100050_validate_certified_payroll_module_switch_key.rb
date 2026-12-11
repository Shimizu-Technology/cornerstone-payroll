# frozen_string_literal: true

require_relative "support/module_switch_key_constraint"

# Certified payroll CP-0.1 companion migration: validates the expanded
# company_module_switches_key_check added NOT VALID by
# AddCertifiedPayrollModuleSwitchKey. VALIDATE CONSTRAINT takes only
# SHARE UPDATE EXCLUSIVE, so writers keep working; it runs with row security
# off to see every company's rows. Rolling back leaves the allowlist as it is
# (the key is removed by the earlier migration's rollback) but still refuses
# while payroll.certified_payroll history exists.
class ValidateCertifiedPayrollModuleSwitchKey < ActiveRecord::Migration[8.1]
  include ModuleSwitchKeyConstraint

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    # Parsing first refuses a missing or unrecognized constraint before DDL.
    current_allowed_keys!
    validate_check_constraint :company_module_switches, name: KEY_CHECK_CONSTRAINT
  end

  def down
    lock_module_switches!
    if connection.select_value("SELECT EXISTS (SELECT 1 FROM company_module_switches WHERE key = 'payroll.certified_payroll')")
      raise ActiveRecord::IrreversibleMigration,
        "Certified payroll module history must be retained. Switch off Certified payroll and roll back the application code."
    end
  end
end
