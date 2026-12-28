# frozen_string_literal: true

FactoryBot.define do
  factory :timekeeping_self_approval_grant do
    company
    user
    grant_reason { "Owner rarely clocks in; nobody else approves their time" }
    granted_by_user { association(:user, role: :org_admin, organization: company.organization, company: company) }
    granted_at { Time.current }
  end
end
