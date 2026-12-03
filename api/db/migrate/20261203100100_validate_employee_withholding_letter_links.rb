# frozen_string_literal: true

class ValidateEmployeeWithholdingLetterLinks < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    add_index :employee_w4_elections, :employee_withholding_letter_id,
      where: "employee_withholding_letter_id IS NOT NULL", unique: true, algorithm: :concurrently,
      name: :idx_w4_elections_once_per_withholding_letter, if_not_exists: true
    validate_foreign_key :employee_w4_elections, name: :fk_w4_elections_withholding_letter
    validate_check_constraint :employee_w4_elections, name: :w4_elections_agency_evidence
    validate_check_constraint :employee_hr_tasks, name: :employee_hr_tasks_source_type
  end

  def down
    # Keep the already-validated constraints in place.
  end
end
