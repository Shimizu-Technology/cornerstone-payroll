# frozen_string_literal: true

class ValidateEmployeeW4DraftLinks < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    execute "SET lock_timeout = '5s'"
    validate_foreign_key :employee_w4_drafts, name: :fk_w4_drafts_employee_link
    validate_foreign_key :employee_w4_drafts, name: :fk_w4_drafts_user
  ensure
    execute "RESET lock_timeout"
  end

  def down
    # Existing rows stay validated.
  end
end
