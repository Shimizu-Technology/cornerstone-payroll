# frozen_string_literal: true

require_relative "support/organization_module_switch_key_constraint"

# Phase 4 slice p4.05 (#997): allows the org.tax_practice.native_clock_master
# organization switch key (TaxPracticeNativeMaster), off everywhere until the
# p4.08 cutover. Every other key in organization_module_switches_key_check is
# kept, read from its live definition.
#
# The wider allowlist is added NOT VALID and then validated in its own
# transaction (SHARE UPDATE EXCLUSIVE, so writers keep working), each step
# under a 5s lock_timeout, and each skipped when a rerun after an
# interruption finds it already done.
class AddTaxPracticeNativeClockMasterSwitchKey < ActiveRecord::Migration[8.1]
  include OrganizationModuleSwitchKeyConstraint

  disable_ddl_transaction!

  NATIVE_CLOCK_MASTER_KEY = "org.tax_practice.native_clock_master"

  def up
    transaction do
      lock_organization_module_switches!
      keys = current_organization_allowed_keys!
      replace_organization_key_check(keys + [ NATIVE_CLOCK_MASTER_KEY ], validate: false) unless keys.include?(NATIVE_CLOCK_MASTER_KEY)
    end
    transaction do
      execute "SET LOCAL lock_timeout = '5s'"
      execute "SET LOCAL row_security = off"
      unless organization_key_check_validated?
        validate_check_constraint :organization_module_switches, name: ORGANIZATION_KEY_CHECK_CONSTRAINT
      end
    end
  end

  def down
    transaction do
      lock_organization_module_switches!
      if select_value("SELECT EXISTS (SELECT 1 FROM organization_module_switches WHERE key = #{connection.quote(NATIVE_CLOCK_MASTER_KEY)})")
        raise ActiveRecord::IrreversibleMigration,
          "Tax Practice timekeeping master history must be retained. Switch it off and roll back the application code."
      end

      keys = current_organization_allowed_keys!
      replace_organization_key_check(keys - [ NATIVE_CLOCK_MASTER_KEY ], validate: true) if keys.include?(NATIVE_CLOCK_MASTER_KEY)
    end
  end
end
