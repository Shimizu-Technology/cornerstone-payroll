# frozen_string_literal: true

require "rails_helper"

RSpec.describe "GET /api/v1/auth/me entitlements", type: :request do
  include EmployeeLinkHelpers

  let(:organization) { create(:organization, client_limit: 3) }
  let(:company) { create(:company, organization: organization) }
  let(:other_org) { create(:organization) }
  let(:other_company) { create(:company, organization: other_org) }
  let(:super_admin) { create(:user, company: company, role: :super_admin, view_as_allowed: true, clerk_id: "user_support_entitlements") }

  let(:commercial_keys) { %w[company_plan company_addons payer_type limits_summary organization_modules organization_enforcement_mode] }

  def sign_in(user)
    allow_any_instance_of(ApplicationController).to receive(:auth_disabled?).and_return(true)
    allow_any_instance_of(ApplicationController).to receive(:current_user).and_return(user)
    allow_any_instance_of(ApplicationController).to receive(:current_user_id).and_return(user.id)
  end

  def entitlements
    response.parsed_body.fetch("entitlements")
  end

  before do
    assigner = PlatformEntitlements::InitialAssigner.new(actor: super_admin, reason: "Spec plan")
    TenantScope.as_system(reason: "Spec setup") do
      assigner.assign_organization!(organization: organization, enforcement_mode: "enforced", enabled_module_keys: %w[org.tax_practice])
      assigner.assign_company!(company: company, plan_key: "workforce_suite", enforcement_mode: "enforced", payer_type: "client")
    end
  end

  it "returns the full summary for staff" do
    sign_in(create(:user, company: company, role: :org_admin))
    get "/api/v1/auth/me", headers: { "X-Company-Id" => company.id.to_s }

    expect(response).to have_http_status(:ok), response.body
    expect(entitlements).to include(
      "organization_id" => organization.id, "organization_modules" => %w[org.tax_practice org.website],
      "organization_enforcement_mode" => "enforced", "company_id" => company.id, "company_plan" => "workforce_suite",
      "company_modules" => %w[core.payroll company.portals_and_hr company.timekeeping], "payer_type" => "client",
      "enforcement_mode" => "enforced"
    )
    expect(entitlements.dig("limits_summary", "live_payroll_clients")).to include("count" => 1, "limit" => 3)
  end

  it "follows the selected company's organization for a cross-organization super admin" do
    sign_in(super_admin)
    get "/api/v1/auth/me", headers: { "X-Company-Id" => other_company.id.to_s }

    expect(response).to have_http_status(:ok), response.body
    expect(entitlements).to include("organization_id" => other_org.id, "organization_modules" => [], "organization_legacy" => true,
      "company_id" => other_company.id, "company_plan" => nil, "company_legacy" => true, "enforcement_mode" => "advisory")
  end

  it "returns only organization modules for tax-only staff" do
    sign_in(create(:user, company: company, role: :tax_only))
    get "/api/v1/auth/me"

    expect(response).to have_http_status(:ok), response.body
    expect(entitlements).to eq("organization_modules" => %w[org.tax_practice org.website])
  end

  it "omits commercial and capacity fields for client users and employees" do
    client = create(:user, :with_client_assignment, company: company, role: :client)
    sign_in(client)
    get "/api/v1/auth/me"
    expect(response).to have_http_status(:ok), response.body
    expect(entitlements).to eq("company_modules" => %w[core.payroll company.portals_and_hr company.timekeeping], "enforcement_mode" => "enforced")

    sign_in(create(:user, company: company, role: :portal_employee))
    get "/api/v1/auth/me"
    expect(response).to have_http_status(:ok), response.body
    expect(entitlements.keys & commercial_keys).to be_empty
  end

  context "when viewing as a client" do
    let(:client) { create(:user, :with_client_assignment, company: company, role: :client, clerk_id: "user_client_entitlements") }

    around do |example|
      saved = ENV["REQUIRE_MFA"]
      ENV["REQUIRE_MFA"] = "true"
      example.run
    ensure
      ENV["REQUIRE_MFA"] = saved
    end

    it "scopes the summary to the viewed user" do
      authenticated = bearer(super_admin.clerk_id, fva: [ 1, 1 ], two_factor_enabled: true)
      post "/api/v1/auth/view_as", params: { target_type: "client", target_id: client.id, reason: "Check client navigation" },
        as: :json, headers: authenticated.merge("X-Company-Id" => company.id.to_s)
      expect(response).to have_http_status(:created), response.body

      get "/api/v1/auth/me", headers: authenticated.merge(ViewAsGrant::HEADER => response.parsed_body.fetch("token"))
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("user", "role")).to eq("client")
      expect(entitlements.keys).to match_array(%w[company_modules enforcement_mode])
    end
  end
end
