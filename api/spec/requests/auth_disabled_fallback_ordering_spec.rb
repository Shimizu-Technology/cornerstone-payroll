# frozen_string_literal: true

require "rails_helper"

RSpec.describe "AUTH_ENABLED=false fallback user ordering", type: :request do
  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization) }

  it "deterministically selects the lowest-id allowed admin even after updating the first user row" do
    previous_auth = ENV["AUTH_ENABLED"]
    ENV["AUTH_ENABLED"] = "false"

    first_admin = create(:user, company: company, organization: organization, role: "super_admin", active: true)
    _second_admin = create(:user, company: company, organization: organization, role: "org_admin", active: true)

    # Simulate an activity update moving first_admin's tuple in PostgreSQL MVCC heap order.
    first_admin.update!(last_active_at: Time.current, name: "Updated First Admin")

    get "/api/v1/auth/me"

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("user", "id")).to eq(first_admin.id)
  ensure
    ENV["AUTH_ENABLED"] = previous_auth
  end

  it "deterministically selects the lowest-id allowed non-admin when no admin exists" do
    previous_auth = ENV["AUTH_ENABLED"]
    ENV["AUTH_ENABLED"] = "false"

    first_staff = create(:user, company: company, organization: organization, role: "accountant", active: true)
    _second_staff = create(:user, company: company, organization: organization, role: "manager", active: true)

    first_staff.update!(last_active_at: Time.current, name: "Updated First Staff")

    get "/api/v1/auth/me"

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("user", "id")).to eq(first_staff.id)
  ensure
    ENV["AUTH_ENABLED"] = previous_auth
  end
end
