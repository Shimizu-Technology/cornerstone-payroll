# frozen_string_literal: true

require_relative "support/module_switch_key_constraint"

# M4.5 p3.03: allows the payroll.register_import module switch key (Register
# import across tax years, off by default per client). Strictly parses the live
# company_module_switches_key_check definition so every other key, including
# keys added by migrations merged in any order (such as payroll.firm_ops), is
# preserved on upgrade and rollback; it fails before any DDL if the constraint
# is missing, compound or only partly parseable. The expanded constraint is
# added NOT VALID; ValidatePayrollRegisterImportModuleSwitchKey validates it.
class AddPayrollRegisterImportModuleSwitchKey < ActiveRecord::Migration[8.1]
  include ModuleSwitchKeyConstraint

  REGISTER_IMPORT_KEY = "payroll.register_import"

  def up
    lock_module_switches!
    replace_key_check((current_allowed_keys! + [ REGISTER_IMPORT_KEY ]).uniq, validate: false)
  end

  def down
    lock_module_switches!
    if connection.select_value("SELECT EXISTS (SELECT 1 FROM company_module_switches WHERE key = #{connection.quote(REGISTER_IMPORT_KEY)})")
      raise ActiveRecord::IrreversibleMigration,
        "Register import module history must be retained. Switch off Register import and roll back the application code."
    end

    remaining_keys = current_allowed_keys! - [ REGISTER_IMPORT_KEY ]
    raise ActiveRecord::IrreversibleMigration, "Cannot remove #{REGISTER_IMPORT_KEY} when no other module keys remain." if remaining_keys.empty?

    replace_key_check(remaining_keys, validate: true)
  end
end
