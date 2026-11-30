# frozen_string_literal: true

class EmployeeHrTaskEvent < ApplicationRecord
  belongs_to :company
  belongs_to :employee_hr_task
  belongs_to :actor, class_name: "User", optional: true
end
