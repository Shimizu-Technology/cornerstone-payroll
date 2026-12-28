# frozen_string_literal: true

require_relative "support/module_switch_key_constraint"

# Certified payroll CP-2.2 (docs/certified-payroll/BUILD_PLAN.md): allows the
# payroll.certified_payroll.portal_exports module switch key, a child of
# Certified payroll that opens per-project portal code mappings and the CSV
# export of a weekly report. Off by default and demo-only until release.
# Every other key in company_module_switches_key_check is kept, read from its
# live definition (ModuleSwitchKeyConstraint), so keys added by concurrent
# migrations survive an upgrade and a rollback. Rolling back fails while any
# history for the key exists, because module activation history is retained.
#
# The changed allowlist is added NOT VALID and then validated in its own
# transaction (SHARE UPDATE EXCLUSIVE, so writers keep working), each step
# under a 5s lock_timeout with row security off, and each skipped when a rerun
# after an interruption finds it already done.
class AddCertifiedPayrollPortalExportsModuleSwitchKey < ActiveRecord::Migration[8.1]
  include ModuleSwitchKeyConstraint

  disable_ddl_transaction!

  PORTAL_EXPORTS_KEY = "payroll.certified_payroll.portal_exports"

  def up
    transaction do
      lock_module_switches!
      keys = current_allowed_keys!
      replace_key_check(keys + [ PORTAL_EXPORTS_KEY ], validate: false) unless keys.include?(PORTAL_EXPORTS_KEY)
    end
    validate_key_check!
  end

  def down
    transaction do
      lock_module_switches!
      if connection.select_value("SELECT EXISTS (SELECT 1 FROM company_module_switches WHERE key = #{connection.quote(PORTAL_EXPORTS_KEY)})")
        raise ActiveRecord::IrreversibleMigration,
          "Certified payroll portal exports module history must be retained. Switch it off and roll back the application code."
      end

      keys = current_allowed_keys!
      remaining_keys = keys - [ PORTAL_EXPORTS_KEY ]
      raise ActiveRecord::IrreversibleMigration, "Cannot remove #{PORTAL_EXPORTS_KEY} when no other module keys remain." if remaining_keys.empty?

      replace_key_check(remaining_keys, validate: false) if keys.include?(PORTAL_EXPORTS_KEY)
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
