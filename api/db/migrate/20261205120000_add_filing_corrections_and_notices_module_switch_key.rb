# frozen_string_literal: true

# M4.5 p1.01: stages the expanded company_module_switches_key_check constraint
# allowing payroll.filing_corrections_and_notices (Corrected filings, notices &
# commit receipts, off by default per client) as NOT VALID under a bounded lock
# timeout while keeping the existing validated company_module_switches_key_check
# in place until the companion migration validates and swaps it.
class AddFilingCorrectionsAndNoticesModuleSwitchKey < ActiveRecord::Migration[8.1]
  STAGED_CONSTRAINT = "company_module_switches_key_check_m45_p1"
  PREVIOUS_KEYS = %w[
    hr.checklists hr.checklists.client_view hr.i9_dates hr.new_hire_report hr.policies hr.credentials
    hr.final_pay_proof hr.w4_summary hr.w4_digital hr.pto_handoff payroll.remittance_estimates
    payroll.remittance_recording payroll.remittance_tax_dates payroll.remittance_client_view
    payroll.remittance_queue hr.signed_form_uploads hr.w9_digital hr.w4_assisted_signing
  ].freeze
  KEYS = (PREVIOUS_KEYS + %w[payroll.filing_corrections_and_notices]).freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    add_check_constraint :company_module_switches,
      "key IN (#{KEYS.map { |key| connection.quote(key) }.join(', ')})",
      name: STAGED_CONSTRAINT,
      validate: false
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    remove_check_constraint :company_module_switches, name: STAGED_CONSTRAINT, if_exists: true
  end
end
