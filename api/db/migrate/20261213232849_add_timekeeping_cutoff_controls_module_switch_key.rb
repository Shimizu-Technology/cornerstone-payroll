# frozen_string_literal: true

require_relative "support/module_switch_key_constraint"

# Allows the timekeeping.cutoff_controls module switch key (p3.06, #879): off
# by default for every company and demo-only. Every other key in
# company_module_switches_key_check is kept, read from its live definition
# (ModuleSwitchKeyConstraint), so keys added by concurrent migrations survive
# an upgrade and a rollback. Rolling back fails while any cutoff switch
# history exists, because module activation history is retained.
#
# The changed allowlist is added NOT VALID and then validated in its own
# transaction (SHARE UPDATE EXCLUSIVE, so writers keep working), each step
# under a 5s lock_timeout with row security off, and each skipped when a rerun
# after an interruption finds it already done.
class AddTimekeepingCutoffControlsModuleSwitchKey < ActiveRecord::Migration[8.1]
  include ModuleSwitchKeyConstraint

  disable_ddl_transaction!

  CUTOFF_KEY = "timekeeping.cutoff_controls"

  def up
    transaction do
      lock_module_switches!
      keys = current_allowed_keys!
      replace_key_check(keys + [ CUTOFF_KEY ], validate: false) unless keys.include?(CUTOFF_KEY)
    end
    validate_key_check!
  end

  def down
    transaction do
      lock_module_switches!
      if connection.select_value("SELECT EXISTS (SELECT 1 FROM company_module_switches WHERE key = #{connection.quote(CUTOFF_KEY)})")
        raise ActiveRecord::IrreversibleMigration,
          "Cutoff controls module history must be retained. Switch it off and roll back the application code."
      end

      keys = current_allowed_keys!
      remaining_keys = keys - [ CUTOFF_KEY ]
      raise ActiveRecord::IrreversibleMigration, "Cannot remove #{CUTOFF_KEY} when no other module keys remain." if remaining_keys.empty?

      replace_key_check(remaining_keys, validate: false) if keys.include?(CUTOFF_KEY)
    end
    validate_key_check!
  end

  private

  def validate_key_check!
    transaction do
      execute "SET LOCAL lock_timeout = '5s'"
      execute "SET LOCAL row_security = off"
      validate_check_constraint :company_module_switches, name: KEY_CHECK_CONSTRAINT unless key_check_validated?
    end
  end
end
