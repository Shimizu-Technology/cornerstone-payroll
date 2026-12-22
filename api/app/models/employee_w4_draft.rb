# frozen_string_literal: true

# A W-4 in progress. It belongs to an app link and its user, or to an emailed
# W-4 link (w4_draft_owner_check), never both.
class EmployeeW4Draft < ApplicationRecord
  self.filter_attributes += %i[entries visited_steps confirmation_session_sha256]

  belongs_to :company
  belongs_to :employee
  belongs_to :employee_account_link, optional: true
  belongs_to :user, optional: true
  belongs_to :employee_w4_invite, optional: true

  scope :unexpired, -> { where("expires_at > ?", Time.current) }

  def self.for_link(link)
    where(company_id: link.company_id, employee_id: link.employee_id, employee_account_link_id: link.id, user_id: link.user_id)
  end

  def self.for_invite(invite)
    where(company_id: invite.company_id, employee_id: invite.employee_id, employee_w4_invite_id: invite.id)
  end
end
