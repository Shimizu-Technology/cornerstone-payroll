# frozen_string_literal: true

class ValidateFilingCorrectionsAndNoticesModuleSwitchKey < ActiveRecord::Migration[8.1]
  def up
    validate_check_constraint :company_module_switches, name: :company_module_switches_key_check
  end

  def down
    # Constraint validation is a no-op on rollback.
  end
end
