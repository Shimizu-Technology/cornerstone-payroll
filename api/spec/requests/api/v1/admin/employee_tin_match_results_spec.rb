# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Staff IRS TIN match results", type: :request do
  include W9SpecHelpers
  include EmployeeLinkHelpers

  let(:company) { create(:company) }
  let(:admin) { create(:user, role: :org_admin, company: company, organization: company.organization, clerk_id: "clerk_tin_admin") }
  let(:payroll_staff) { create(:user, role: :accountant, company: company, organization: company.organization, clerk_id: "clerk_tin_staff") }
  let(:client_manager) do
    create(:user, :with_client_assignment, role: :client, client_access_level: "manager", company: company,
      organization: company.organization, clerk_id: "clerk_tin_client")
  end
  let(:contractor) do
    create(:employee, company: company, employment_type: "contractor", contractor_type: "individual",
      ssn_encrypted: W9SpecHelpers::SYNTHETIC_SSN)
  end
  let(:path) { "/api/v1/admin/employees/#{contractor.id}/tin_match_results" }

  before { stub_w9_fingerprint_key! }

  def headers(user)
    bearer(user.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true).merge("X-Company-Id" => company.id.to_s)
  end

  it "lets client configuration staff record a result and read the status, without returning a TIN or name" do
    get path, headers: headers(admin)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("data", "status")).to eq("not_checked")

    post path, params: { result: "mismatch", source: "irs_interactive", checked_on: "2026-06-01" }, headers: headers(admin), as: :json
    expect(response).to have_http_status(:created), response.body
    expect(response.parsed_body.dig("data", "status")).to eq("mismatch")
    expect(response.parsed_body.dig("data", "history").sole).to include("result" => "mismatch", "source" => "irs_interactive")
    expect(response.body).not_to include("1010", contractor.last_name)

    post path, params: { result: "maybe", source: "irs_interactive", checked_on: "2026-06-01" }, headers: headers(admin), as: :json
    expect(response).to have_http_status(:unprocessable_content)
  end

  it "refuses payroll staff without client configuration, and client logins" do
    post path, params: { result: "match", source: "irs_interactive", checked_on: "2026-06-01" }, headers: headers(payroll_staff), as: :json
    expect(response).to have_http_status(:forbidden)
    get path, headers: headers(client_manager)
    expect(response).to have_http_status(:forbidden)
    expect(TenantScope.with_company(company.id) { EmployeeTinMatchResult.count }).to eq(0)
  end

  it "answers 404 for another company's worker" do
    other = create(:company)
    stranger = create(:employee, company: other, employment_type: "contractor", contractor_type: "individual",
      ssn_encrypted: "899-43-7070")
    post "/api/v1/admin/employees/#{stranger.id}/tin_match_results",
      params: { result: "match", source: "irs_interactive", checked_on: "2026-06-01" }, headers: headers(admin), as: :json
    expect(response).to have_http_status(:not_found)
  end
end
