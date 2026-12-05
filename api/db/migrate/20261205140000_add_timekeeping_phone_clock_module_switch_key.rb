# frozen_string_literal: true

# Allows the timekeeping.phone_clock module switch key (off by default per company;
# demo-only in Phase 1). Reads the existing constraint definition so concurrent
# module switch keys (such as payroll.filing_corrections_and_notices) are preserved
# on both upgrade and rollback. Rolling back fails while any phone clock history
# exists, because module activation history is retained.
class AddTimekeepingPhoneClockModuleSwitchKey < ActiveRecord::Migration[8.1]
  CONSTRAINT = "company_module_switches_key_check"
  PHONE_CLOCK_KEY = "timekeeping.phone_clock"
  KEY_PATTERN = /'([a-z][a-z0-9_]*(?:\.[a-z][a-z0-9_]*)+)'/
  FALLBACK_PREVIOUS_KEYS = %w[
    hr.checklists hr.checklists.client_view hr.i9_dates hr.new_hire_report hr.policies hr.credentials
    hr.final_pay_proof hr.w4_summary hr.w4_digital hr.pto_handoff payroll.remittance_estimates
    payroll.remittance_recording payroll.remittance_tax_dates payroll.remittance_client_view
    payroll.remittance_queue hr.signed_form_uploads hr.w9_digital hr.w4_assisted_signing
  ].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    execute "LOCK TABLE company_module_switches IN ACCESS EXCLUSIVE MODE"
    keys = (current_allowed_keys + [ PHONE_CLOCK_KEY ]).uniq
    replace_key_check(keys, validate: false)
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE company_module_switches IN ACCESS EXCLUSIVE MODE"
    if connection.select_value("SELECT EXISTS (SELECT 1 FROM company_module_switches WHERE key = #{connection.quote(PHONE_CLOCK_KEY)})")
      raise ActiveRecord::IrreversibleMigration, "Phone clock module history must be retained. Switch off Phone clock and roll back the application code."
    end

    remaining_keys = current_allowed_keys - [ PHONE_CLOCK_KEY ]
    raise ActiveRecord::IrreversibleMigration, "Cannot remove #{PHONE_CLOCK_KEY} when no other module keys remain." if remaining_keys.empty?

    replace_key_check(remaining_keys, validate: true)
  end

  private

  def current_allowed_keys
    definition = connection.select_value(<<~SQL)
      SELECT pg_get_constraintdef(c.oid)
      FROM pg_constraint c
      JOIN pg_class t ON t.oid = c.conrelid
      JOIN pg_namespace n ON n.oid = t.relnamespace
      WHERE n.nspname = current_schema()
        AND t.relname = 'company_module_switches'
        AND c.conname = #{connection.quote(CONSTRAINT)}
    SQL
    return FALLBACK_PREVIOUS_KEYS if definition.blank?

    keys = definition.scan(KEY_PATTERN).flatten.uniq
    keys.presence || FALLBACK_PREVIOUS_KEYS
  end

  def replace_key_check(keys, validate:)
    remove_check_constraint :company_module_switches, name: CONSTRAINT
    add_check_constraint :company_module_switches,
      "key IN (#{keys.map { |key| connection.quote(key) }.join(', ')})",
      name: CONSTRAINT,
      validate: validate
  end
end
