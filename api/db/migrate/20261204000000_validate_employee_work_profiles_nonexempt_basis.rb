# frozen_string_literal: true

class ValidateEmployeeWorkProfilesNonexemptBasis < ActiveRecord::Migration[8.1]
  def up
    TenantScope.as_system(reason: "Validate historical nonexempt employee work profiles") do
      execute "SET LOCAL lock_timeout = '5s'"
      validate_check_constraint :employee_work_profiles, name: "employee_work_profiles_nonexempt_basis_check"
    end
  end

  def down
    # The original migration owns the constraint. Keep it validated on rollback.
  end
end
