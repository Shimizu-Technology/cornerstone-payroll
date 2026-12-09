# frozen_string_literal: true

require_relative "support/module_switch_key_constraint"

# M4.5 p3.03 companion migration: validates the expanded
# company_module_switches_key_check added NOT VALID by
# AddPayrollRegisterImportModuleSwitchKey. VALIDATE CONSTRAINT takes only
# SHARE UPDATE EXCLUSIVE, so writers keep working; it runs with row security
# off to see every company's rows. Rolling back leaves the allowlist as it is
# (the key is removed by the earlier migration's rollback) but still refuses
# while payroll.register_import history exists.
class ValidatePayrollRegisterImportModuleSwitchKey < ActiveRecord::Migration[8.1]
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
    if connection.select_value("SELECT EXISTS (SELECT 1 FROM company_module_switches WHERE key = 'payroll.register_import')")
      raise ActiveRecord::IrreversibleMigration,
        "Register import module history must be retained. Switch off Register import and roll back the application code."
    end
  end
end
