# frozen_string_literal: true

require_relative "support/final_pay_rehearsal_guards"
require_relative "support/module_switch_key_constraint"

# AP-8: lets a real company rehearse final pay once an admin turns on
# timekeeping.final_pay_rehearsal for it, off by default for every company.
#
# - Allows the new key in company_module_switches_key_check. Every other key is
#   kept, read from the live definition (ModuleSwitchKeyConstraint). The
#   changed allowlist is added NOT VALID, then validated in its own transaction
#   so writers keep working.
# - Narrows guard_final_pay_rehearsal_insert(): it still refuses every row that
#   isn't for a demo company, except for an active live company whose Phone
#   clock (with go-live results) and Final pay rehearsal switches are open. The
#   evidence guards (no change, delete or truncate) are untouched. The guard
#   names its schema and pins search_path, so a temporary table can't stand in
#   for companies or company_module_switches.
#
# Rolling back is refused while any switch history for the key or any rehearsal
# of a real company exists, because both are kept as evidence.
class NarrowFinalPayRehearsalGuardForModuleSwitch < ActiveRecord::Migration[8.1]
  include ModuleSwitchKeyConstraint

  disable_ddl_transaction!

  FINAL_PAY_REHEARSAL_KEY = "timekeeping.final_pay_rehearsal"

  def up
    transaction do
      lock_module_switches!
      keys = current_allowed_keys!
      replace_key_check(keys + [ FINAL_PAY_REHEARSAL_KEY ], validate: false) unless keys.include?(FINAL_PAY_REHEARSAL_KEY)
      execute FinalPayRehearsalGuards.insert_guard_sql(allow_real_companies: true, schema: current_schema_name)
    end
    validate_key_check!
  end

  def down
    transaction do
      lock_module_switches!
      # Same order as a rehearsal write: switches, then rehearsals. No rehearsal
      # can commit between the check and the restored guard.
      execute "LOCK TABLE timekeeping_final_pay_rehearsals IN SHARE ROW EXCLUSIVE MODE"
      refuse_if_evidence_exists!

      keys = current_allowed_keys!
      remaining_keys = keys - [ FINAL_PAY_REHEARSAL_KEY ]
      if remaining_keys.empty?
        raise ActiveRecord::IrreversibleMigration, "Cannot remove #{FINAL_PAY_REHEARSAL_KEY} when no other module keys remain."
      end

      execute FinalPayRehearsalGuards.insert_guard_sql(allow_real_companies: false, schema: current_schema_name)
      replace_key_check(remaining_keys, validate: false) if keys.include?(FINAL_PAY_REHEARSAL_KEY)
    end
    validate_key_check!
  end

  private

  def current_schema_name
    connection.select_value("SELECT current_schema()")
  end

  def refuse_if_evidence_exists!
    if connection.select_value("SELECT EXISTS (SELECT 1 FROM company_module_switches WHERE key = #{connection.quote(FINAL_PAY_REHEARSAL_KEY)})")
      raise ActiveRecord::IrreversibleMigration,
        "Final pay rehearsal module history must be retained. Switch it off and roll back the application code."
    end
    return unless connection.select_value(<<~SQL)
      SELECT EXISTS (
        SELECT 1 FROM timekeeping_final_pay_rehearsals rehearsal
        JOIN companies company ON company.id = rehearsal.company_id
        WHERE company.demo = false
      )
    SQL

    raise ActiveRecord::IrreversibleMigration,
      "Final pay rehearsals of real companies must be retained. Roll back the application code and keep this guard."
  end

  def validate_key_check!
    transaction do
      execute "SET LOCAL lock_timeout = '5s'"
      execute "SET LOCAL row_security = off"
      validate_check_constraint :company_module_switches, name: KEY_CHECK_CONSTRAINT unless key_check_validated?
    end
  end
end
