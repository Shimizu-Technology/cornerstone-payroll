# frozen_string_literal: true

class ValidateW4EmployeeAppActivation < ActiveRecord::Migration[8.1]
  def up
    TenantScope.as_system(reason: "Validate self-service W-4 activation history constraint") do
      execute "SET LOCAL lock_timeout = '5s'"
      validate_check_constraint :employee_app_activations, name: "employee_app_activations_part_check"
    end
  end

  def down
    # The preceding migration owns the constraint.
  end
end
