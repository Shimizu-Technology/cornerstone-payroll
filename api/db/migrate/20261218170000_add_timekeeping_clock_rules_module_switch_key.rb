# frozen_string_literal: true

require_relative "support/module_switch_key_constraint"

# Allows the timekeeping.clock_rules module switch key (AP-1): clock rules,
# hours alerts, work category switches, auto-approval and reversible review
# batches for a real company, off by default for every company. Every other
# key in company_module_switches_key_check is kept, read from its live
# definition (ModuleSwitchKeyConstraint), so keys added by concurrent
# migrations survive an upgrade and a rollback. Rolling back fails while any
# clock rules switch history exists, because module activation history is
# retained.
#
# The changed allowlist is added NOT VALID and then validated in its own
# transaction (SHARE UPDATE EXCLUSIVE, so writers keep working), each step
# under a 5s lock_timeout with row security off, and each skipped when a rerun
# after an interruption finds it already done.
class AddTimekeepingClockRulesModuleSwitchKey < ActiveRecord::Migration[8.1]
  include ModuleSwitchKeyConstraint

  disable_ddl_transaction!

  CLOCK_RULES_KEY = "timekeeping.clock_rules"

  def up
    transaction do
      lock_module_switches!
      keys = current_allowed_keys!
      replace_key_check(keys + [ CLOCK_RULES_KEY ], validate: false) unless keys.include?(CLOCK_RULES_KEY)
    end
    validate_key_check!
  end

  def down
    transaction do
      lock_module_switches!
      if connection.select_value("SELECT EXISTS (SELECT 1 FROM company_module_switches WHERE key = #{connection.quote(CLOCK_RULES_KEY)})")
        raise ActiveRecord::IrreversibleMigration,
          "Clock rules module history must be retained. Switch it off and roll back the application code."
      end

      keys = current_allowed_keys!
      remaining_keys = keys - [ CLOCK_RULES_KEY ]
      raise ActiveRecord::IrreversibleMigration, "Cannot remove #{CLOCK_RULES_KEY} when no other module keys remain." if remaining_keys.empty?

      replace_key_check(remaining_keys, validate: false) if keys.include?(CLOCK_RULES_KEY)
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
