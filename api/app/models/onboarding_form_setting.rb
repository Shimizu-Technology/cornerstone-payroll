# frozen_string_literal: true

# A company's "ask everyone for a new form" choice (owner decision, Dec 20).
# When it's on, a bulk request preselects every worker who hasn't completed a
# form since it was turned on, and the email asks for a new form. It never
# changes withholding: an employee's W-4 stays in effect until a new one does
# (26 CFR 31.3402(f)(4)-1(a)).
#
# w4_link_delivery (on by default): a worker who doesn't use the employee app
# gets an emailed W-4 link instead of an app invite
# (docs/design/LOGIN_FREE_W4_LINK_2026-12-22.md §5).
class OnboardingFormSetting < ApplicationRecord
  belongs_to :company
  belongs_to :updated_by, class_name: "User", optional: true

  def self.for(company)
    find_by(company_id: company.id) || new(company: company)
  end

  def redo_all?
    redo_all_since.present?
  end
end
