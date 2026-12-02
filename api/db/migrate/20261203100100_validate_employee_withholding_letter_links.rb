# frozen_string_literal: true

class ValidateEmployeeWithholdingLetterLinks < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    validate_foreign_key :employee_w4_elections, name: :fk_w4_elections_withholding_letter
    validate_check_constraint :employee_w4_elections, name: :w4_elections_agency_evidence
    validate_check_constraint :employee_hr_tasks, name: :employee_hr_tasks_source_type
  end

  def down
    # Keep the already-validated constraints in place.
  end
end
