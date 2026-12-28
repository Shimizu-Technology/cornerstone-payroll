# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Client birth date privacy", type: :request do
  include EmployeeLinkHelpers

  let(:company) { create(:company, name: "Example Bakery") }
  let(:staff) { create(:user, company: company, role: "super_admin", view_as_allowed: true, clerk_id: "user_dob_staff") }
  let(:manager) { create(:user, :with_client_assignment, company: company, role: "client", clerk_id: "user_dob_manager") }
  let(:viewer) do
    create(:user, :with_client_assignment, company: company, role: "client", client_access_level: "viewer", clerk_id: "user_dob_viewer")
  end
  let!(:employee) { create(:employee, company: company, last_name: "Flores", date_of_birth: Date.new(1987, 3, 21)) }

  def headers(user)
    bearer(user.clerk_id, fva: [ 1, 1 ], two_factor_enabled: true).merge("X-Company-Id" => company.id.to_s)
  end

  def viewing_as(user)
    post "/api/v1/auth/view_as", headers: headers(staff), as: :json,
      params: { target_type: "client", target_id: user.id, reason: "Check birth date privacy" }
    expect(response).to have_http_status(:created), response.body
    headers(staff).merge(ViewAsGrant::HEADER => response.parsed_body.fetch("token"))
  end

  it "leaves the birth date out of the employee list for everyone" do
    [ headers(manager), headers(viewer), viewing_as(manager) ].each do |request_headers|
      get "/api/v1/client/employees", headers: request_headers
      expect(response).to have_http_status(:ok), response.body
      row = response.parsed_body.fetch("data").sole
      expect(row).to include("id" => employee.id, "last_name" => "Flores")
      expect(row).not_to have_key("date_of_birth")
      expect(response.body).not_to include("1987-03-21")
    end
  end

  it "keeps it on the detail a manager edits, and leaves it out for a view-only user" do
    get "/api/v1/client/employees/#{employee.id}", headers: headers(manager)
    expect(response.parsed_body.dig("data", "date_of_birth")).to eq("1987-03-21")

    [ headers(viewer), viewing_as(viewer) ].each do |request_headers|
      get "/api/v1/client/employees/#{employee.id}", headers: request_headers
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("data")).not_to have_key("date_of_birth")
      expect(response.body).not_to include("1987-03-21")
    end
  end

  it "keeps the saved date when a manager saves without sending one" do
    patch "/api/v1/client/employees/#{employee.id}", headers: headers(manager), params: { employee: { job_title: "Baker" } }, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("data", "date_of_birth")).to eq("1987-03-21")
    expect(employee.reload).to have_attributes(job_title: "Baker", date_of_birth: Date.new(1987, 3, 21))
  end

  it "hides it in change requests for a view-only user only" do
    requests = [ manager, viewer ].index_with do |user|
      create(:employee_change_request, company: company, employee: employee, requested_by: user, status: :rejected,
        proposed_changes: { date_of_birth: "1986-03-21", pay_rate: 20 }, original_values: { date_of_birth: "1987-03-21", pay_rate: 18 },
        direct_changes_applied: { date_of_birth: "1985-03-21", job_title: "Baker" })
    end

    get "/api/v1/client/employee_change_requests/#{requests.fetch(manager).id}", headers: headers(manager)
    expect(response.parsed_body.dig("data", "proposed_changes", "date_of_birth")).to eq("1986-03-21")
    expect(response.parsed_body.dig("data", "direct_changes_applied", "date_of_birth")).to eq("1985-03-21")

    get "/api/v1/client/employee_change_requests/#{requests.fetch(viewer).id}", headers: headers(viewer)
    expect(response).to have_http_status(:ok), response.body
    # A view-only user sees no pay on any request either (#1597 review 1).
    expect(response.parsed_body.fetch("data")).to include(
      "proposed_changes" => { "date_of_birth" => "[REDACTED]" },
      "original_values" => { "date_of_birth" => "[REDACTED]" },
      "direct_changes_applied" => { "date_of_birth" => "[REDACTED]", "job_title" => "Baker" }
    )
  end

  it "hides it in verification items for a view-only user only, and keeps a blank blank" do
    EmployeeVerificationItem.create!(company: company, employee: employee, event_kind: "profile_change", status: "pending_verification",
      source_actor: manager, changed_fields: %w[date_of_birth last_name],
      before_values: { "date_of_birth" => nil, "last_name" => "Flor" }, after_values: { "date_of_birth" => "1987-03-21", "last_name" => "Flores" })

    get "/api/v1/client/verification_items", headers: headers(manager)
    expect(response.parsed_body.fetch("data").sole.dig("after_values", "date_of_birth")).to eq("1987-03-21")

    get "/api/v1/client/verification_items", headers: headers(viewer)
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("data").sole).to include(
      "changed_fields" => %w[date_of_birth last_name],
      "before_values" => { "date_of_birth" => nil, "last_name" => "Flor" },
      "after_values" => { "date_of_birth" => "[REDACTED]", "last_name" => "Flores" }
    )
  end
end
