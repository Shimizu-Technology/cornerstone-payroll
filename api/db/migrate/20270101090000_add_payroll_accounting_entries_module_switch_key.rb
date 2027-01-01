# frozen_string_literal: true

require_relative "support/module_switch_key_constraint"

# Books step 1, part B1: allows the payroll.accounting_entries module switch
# key. Off by default and demo-only until its page ships. Every other key in
# company_module_switches_key_check is kept (ModuleSwitchKeyConstraint).
# Rolling back fails while any history for the key exists.
class AddPayrollAccountingEntriesModuleSwitchKey < ActiveRecord::Migration[8.1]
  include ModuleSwitchKeyConstraint

  disable_ddl_transaction!

  ACCOUNTING_ENTRIES_KEY = "payroll.accounting_entries"

  def up
    transaction do
      lock_module_switches!
      keys = current_allowed_keys!
      replace_key_check(keys + [ ACCOUNTING_ENTRIES_KEY ], validate: false) unless keys.include?(ACCOUNTING_ENTRIES_KEY)
    end
    validate_key_check!
  end

  def down
    transaction do
      lock_module_switches!
      if connection.select_value("SELECT EXISTS (SELECT 1 FROM company_module_switches WHERE key = #{connection.quote(ACCOUNTING_ENTRIES_KEY)})")
        raise ActiveRecord::IrreversibleMigration,
          "Payroll accounting entries module history must be retained. Switch it off and roll back the application code."
      end

      keys = current_allowed_keys!
      remaining_keys = keys - [ ACCOUNTING_ENTRIES_KEY ]
      replace_key_check(remaining_keys, validate: false) if keys.include?(ACCOUNTING_ENTRIES_KEY)
    end
    validate_key_check!
  end

  private

  def validate_key_check!
    return if key_check_validated?

    transaction do
      execute "SET LOCAL lock_timeout = '5s'"
      execute "SET LOCAL row_security = off"
      validate_check_constraint :company_module_switches, name: KEY_CHECK_CONSTRAINT
    end
  end
end
