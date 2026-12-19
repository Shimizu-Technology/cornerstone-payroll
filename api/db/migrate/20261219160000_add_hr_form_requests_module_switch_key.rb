# frozen_string_literal: true

require_relative "support/module_switch_key_constraint"

# Allows the hr.form_requests module switch key (onboarding spec v5 §5): the
# release gate for form requests and client manager reviews, a child of
# hr.checklists, off by default for every company. Every other
# key in company_module_switches_key_check is kept, read from its live
# definition (ModuleSwitchKeyConstraint), so keys added by concurrent
# migrations survive an upgrade and a rollback. Rolling back fails while any
# form requests switch history exists, because module activation history is
# retained.
#
# The changed allowlist is added NOT VALID and then validated in its own
# transaction (SHARE UPDATE EXCLUSIVE, so writers keep working), each step
# under a 5s lock_timeout with row security off, and each skipped when a rerun
# after an interruption finds it already done.
class AddHrFormRequestsModuleSwitchKey < ActiveRecord::Migration[8.1]
  include ModuleSwitchKeyConstraint

  disable_ddl_transaction!

  FORM_REQUESTS_KEY = "hr.form_requests"

  def up
    transaction do
      lock_module_switches!
      keys = current_allowed_keys!
      replace_key_check(keys + [ FORM_REQUESTS_KEY ], validate: false) unless keys.include?(FORM_REQUESTS_KEY)
    end
    validate_key_check!
  end

  def down
    transaction do
      lock_module_switches!
      if connection.select_value("SELECT EXISTS (SELECT 1 FROM company_module_switches WHERE key = #{connection.quote(FORM_REQUESTS_KEY)})")
        raise ActiveRecord::IrreversibleMigration,
          "Form requests module history must be retained. Switch it off and roll back the application code."
      end

      keys = current_allowed_keys!
      remaining_keys = keys - [ FORM_REQUESTS_KEY ]
      raise ActiveRecord::IrreversibleMigration, "Cannot remove #{FORM_REQUESTS_KEY} when no other module keys remain." if remaining_keys.empty?

      replace_key_check(remaining_keys, validate: false) if keys.include?(FORM_REQUESTS_KEY)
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
