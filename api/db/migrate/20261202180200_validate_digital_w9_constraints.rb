# frozen_string_literal: true

require_relative "20261202180000_add_w9_digital_module_switch_key"
require_relative "20261202180100_create_digital_w9_tables"

class ValidateDigitalW9Constraints < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    execute "SET lock_timeout = '5s'"
    validate_check_constraint :company_module_switches, name: AddW9DigitalModuleSwitchKey::CONSTRAINT
    CreateDigitalW9Tables::DEFERRED_FKS.each do |table, _, _, _, name|
      validate_foreign_key table, name: name
    end
  ensure
    execute "RESET lock_timeout"
  end

  def down
    # Validating existing rows is independent of adding the constraints.
  end
end
