# frozen_string_literal: true

class AddHrTaskInstructions < ActiveRecord::Migration[8.1]
  def up
    execute "SET LOCAL lock_timeout = '5s'"
    add_column :employee_hr_tasks, :instructions, :text
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    remove_column :employee_hr_tasks, :instructions
  end
end
