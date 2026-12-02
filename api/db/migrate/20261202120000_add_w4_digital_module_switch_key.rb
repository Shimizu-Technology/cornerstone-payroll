# frozen_string_literal: true

# W4-2a: allows the hr.w4_digital module key (Digital W-4, under the paper W-4
# summary). The table holds one row per switch change, so the swap validates
# in place under a bounded lock. Rolling back fails while any hr.w4_digital
# history exists, because that history must be retained.
class AddW4DigitalModuleSwitchKey < ActiveRecord::Migration[8.1]
  CONSTRAINT = "company_module_switches_key_check"
  PREVIOUS_KEYS = %w[
    hr.checklists hr.checklists.client_view hr.i9_dates hr.new_hire_report hr.policies hr.credentials
    hr.final_pay_proof hr.w4_summary hr.pto_handoff payroll.remittance_estimates payroll.remittance_recording
    payroll.remittance_tax_dates payroll.remittance_client_view payroll.remittance_queue
  ].freeze
  KEYS = (PREVIOUS_KEYS + %w[hr.w4_digital]).freeze

  def up
    replace_key_check(KEYS)
  end

  def down
    replace_key_check(PREVIOUS_KEYS)
  end

  private

  def replace_key_check(keys)
    execute "SET LOCAL lock_timeout = '5s'"
    remove_check_constraint :company_module_switches, name: CONSTRAINT
    add_check_constraint :company_module_switches, "key IN (#{keys.map { |key| connection.quote(key) }.join(', ')})", name: CONSTRAINT
  end
end
