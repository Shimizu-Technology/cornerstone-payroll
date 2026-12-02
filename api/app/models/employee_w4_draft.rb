# frozen_string_literal: true

class EmployeeW4Draft < ApplicationRecord
  self.filter_attributes += %i[entries visited_steps confirmation_session_sha256]

  belongs_to :company
  belongs_to :employee
  belongs_to :employee_account_link
  belongs_to :user

  scope :unexpired, -> { where("expires_at > ?", Time.current) }

  def self.for_link(link)
    where(company_id: link.company_id, employee_id: link.employee_id, employee_account_link_id: link.id, user_id: link.user_id)
  end
end
