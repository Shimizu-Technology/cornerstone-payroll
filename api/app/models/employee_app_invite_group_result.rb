# frozen_string_literal: true

# What happened to one person in an EmployeeAppInviteGroup. employee_id is the
# ID as requested, so it may not belong to the company ("Employee not found").
class EmployeeAppInviteGroupResult < ApplicationRecord
  belongs_to :company
  belongs_to :employee_app_invite_group

  validates :employee_id, :employee_name, :outcome, presence: true
end
