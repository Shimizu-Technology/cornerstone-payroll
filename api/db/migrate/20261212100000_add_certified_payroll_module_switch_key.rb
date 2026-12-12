# frozen_string_literal: true

require_relative "support/module_switch_key_constraint"

# Certified payroll CP-0.1 (docs/certified-payroll/BUILD_PLAN.md): allows the
# payroll.certified_payroll module switch key (Certified payroll, off by
# default and demo-only until release). Strictly parses the live
# company_module_switches_key_check definition so every other key, including
# keys added by migrations merged in any order, is preserved on upgrade and
# rollback; it fails before any DDL if the constraint is missing, compound or
# only partly parseable. The expanded constraint is added NOT VALID;
# ValidateCertifiedPayrollModuleSwitchKey validates it.
class AddCertifiedPayrollModuleSwitchKey < ActiveRecord::Migration[8.1]
  include ModuleSwitchKeyConstraint

  CERTIFIED_PAYROLL_KEY = "payroll.certified_payroll"

  def up
    lock_module_switches!
    replace_key_check((current_allowed_keys! + [ CERTIFIED_PAYROLL_KEY ]).uniq, validate: false)
  end

  def down
    lock_module_switches!
    if connection.select_value("SELECT EXISTS (SELECT 1 FROM company_module_switches WHERE key = #{connection.quote(CERTIFIED_PAYROLL_KEY)})")
      raise ActiveRecord::IrreversibleMigration,
        "Certified payroll module history must be retained. Switch off Certified payroll and roll back the application code."
    end

    remaining_keys = current_allowed_keys! - [ CERTIFIED_PAYROLL_KEY ]
    raise ActiveRecord::IrreversibleMigration, "Cannot remove #{CERTIFIED_PAYROLL_KEY} when no other module keys remain." if remaining_keys.empty?

    replace_key_check(remaining_keys, validate: true)
  end
end
