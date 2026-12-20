# frozen_string_literal: true

FactoryBot.define do
  factory :timekeeping_lock_grant do
    company
    user
    grantee_kind { user.client? ? "client" : "staff" }
    grant_reason { "Runs this client's payroll" }
    granted_by_user { association(:user, role: :org_admin, organization: company.organization, company: company) }
    granted_at { Time.current }
  end
end
