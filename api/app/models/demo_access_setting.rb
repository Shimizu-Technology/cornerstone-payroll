# frozen_string_literal: true

# One demo company's "Only allow listed addresses" switch. Off (the default):
# a staff admin's invite approves the address it names. On: invites accept
# only addresses already on the list.
class DemoAccessSetting < ApplicationRecord
  belongs_to :company
  belongs_to :updated_by, class_name: "User", optional: true

  validates :company_id, uniqueness: true
  validates :only_listed_addresses, inclusion: { in: [ true, false ] }
  validate :company_is_demo

  private

  def company_is_demo
    errors.add(:company, "must be a demo company") unless company&.demo?
  end
end
