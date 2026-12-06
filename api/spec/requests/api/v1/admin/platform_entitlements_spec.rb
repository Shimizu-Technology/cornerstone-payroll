# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Platform catalog and entitlement read APIs", type: :request do
  let(:organization) { create(:organization, client_limit: 4) }
  let(:other_org) { create(:organization) }
  let(:company) { create(:company, organization: organization, name: "Alpha Co") }
  let(:second_company) { create(:company, organization: organization, name: "Beta Co") }
  let(:other_company) { create(:company, organization: other_org) }
  let(:super_admin) { create(:user, company: company, role: :super_admin) }
  let(:org_admin) { create(:user, company: company, role: :org_admin) }
  let(:admin) { create(:user, company: company, role: :admin) }
  let(:manager) { create(:user, company: company, role: :manager) }
  let(:accountant) { create(:user, company: company, role: :accountant) }

  def sign_in(user)
    allow_any_instance_of(ApplicationController).to receive(:auth_disabled?).and_return(true)
    allow_any_instance_of(ApplicationController).to receive(:current_user).and_return(user)
    allow_any_instance_of(ApplicationController).to receive(:current_user_id).and_return(user.id)
  end

  def assign_plans!
    assigner = PlatformEntitlements::InitialAssigner.new(actor: super_admin, reason: "Spec plan")
    TenantScope.as_system(reason: "Spec setup") do
      assigner.assign_organization!(organization: organization, enforcement_mode: "enforced", enabled_module_keys: %w[org.firm_ops],
        limits: { staff_seat_limit: 2, seasonal_seat_limit: 1 })
      assigner.assign_company!(company: company, plan_key: "portals_hr", addon_module_keys: %w[company.website],
        enforcement_mode: "enforced", payer_type: "client")
    end
  end

  def expect_no_store
    expect(response.headers["Cache-Control"]).to include("private").and include("no-store")
  end

  describe "GET /api/v1/admin/platform/catalog" do
    it "returns modules, switch ownership and plan tiers to staff with no pricing" do
      sign_in(accountant)
      get "/api/v1/admin/platform/catalog"

      expect(response).to have_http_status(:ok)
      expect_no_store
      body = response.parsed_body
      expect(body.dig("modules", "modules").pluck("key")).to include("core.payroll", "org.firm_ops", "company.website")
      expect(body.dig("plans", "plans").pluck("key")).to eq(%w[base portals_hr workforce_suite])
      expect(body.dig("modules", "switches").find { |row| row["key"] == "payroll.register_import" })
        .to include("owning_module" => "company.register_import", "also_entitled_by" => %w[org.firm_ops])
      expect(response.body).not_to match(/price|amount|cost|\$\s*\d/i)
    end

    it "refuses non-staff roles" do
      %i[client tax_only portal_employee].each do |role|
        sign_in(create(:user, company: company, role: role))
        get "/api/v1/admin/platform/catalog"
        expect(response).to have_http_status(:forbidden), role.to_s
        expect_no_store
      end
    end
  end

  describe "GET /api/v1/admin/organizations/:id/entitlements" do
    let(:path) { "/api/v1/admin/organizations/#{organization.id}/entitlements" }

    it "shows a legacy organization as advisory with capacity counts and unassigned companies" do
      company
      second_company
      sign_in(org_admin)
      create(:user, company: company, role: :client)

      get path
      expect(response).to have_http_status(:ok), response.body
      expect_no_store
      body = response.parsed_body
      expect(body).to include("organization_id" => organization.id, "legacy" => true, "enforcement_mode" => "advisory", "module_keys" => [])
      expect(body.dig("capacity", "live_payroll_clients")).to include("count" => 2, "limit" => 4, "unlimited" => false)
      expect(body.dig("capacity", "staff_seats")).to include("count" => 1, "regular_limit" => nil, "unlimited" => true)
      expect(body.fetch("companies").map { |row| row.slice("name", "legacy", "plan_key", "enforcement_mode") }).to eq([
        { "name" => "Alpha Co", "legacy" => true, "plan_key" => nil, "enforcement_mode" => "advisory" },
        { "name" => "Beta Co", "legacy" => true, "plan_key" => nil, "enforcement_mode" => "advisory" }
      ])
    end

    it "shows entitled firm modules, limits and each company's plan" do
      second_company
      assign_plans!
      sign_in(admin)

      get path
      expect(response).to have_http_status(:ok), response.body
      body = response.parsed_body
      expect(body).to include("legacy" => false, "enforcement_mode" => "enforced", "enabled_module_keys" => %w[org.firm_ops],
        "module_keys" => %w[org.firm_ops org.website], "implied_module_keys" => %w[org.website])
      expect(body.fetch("limits")).to include("client_limit" => 4, "staff_seat_limit" => 2, "seasonal_seat_limit" => 1, "custom_domain_limit" => 1)
      expect(body.dig("capacity", "staff_seats")).to include("count" => 1, "capacity" => 2, "over_limit" => false)
      alpha = body.fetch("companies").find { |row| row["name"] == "Alpha Co" }
      expect(alpha).to include("plan_key" => "portals_hr", "addon_module_keys" => %w[company.website], "payer_type" => "client",
        "enforcement_mode" => "enforced", "legacy" => false)
      beta = body.fetch("companies").find { |row| row["name"] == "Beta Co" }
      expect(beta).to include("legacy" => true, "enforcement_mode" => "advisory")
    end

    it "lets a super admin read any organization" do
      sign_in(super_admin)
      get "/api/v1/admin/organizations/#{other_org.id}/entitlements"
      expect(response).to have_http_status(:ok)

      get "/api/v1/admin/organizations/#{Organization.maximum(:id).to_i + 1000}/entitlements"
      expect(response).to have_http_status(:not_found)

      get "/api/v1/admin/organizations/9223372036854775808/entitlements"
      expect(response).to have_http_status(:not_found)
    end

    it "refuses another organization, a mismatched organization header and unauthorized roles" do
      sign_in(org_admin)
      get "/api/v1/admin/organizations/#{other_org.id}/entitlements"
      expect(response).to have_http_status(:forbidden)
      expect_no_store

      get "/api/v1/admin/organizations/#{Organization.maximum(:id).to_i + 1000}/entitlements"
      expect(response).to have_http_status(:forbidden)
      expect_no_store

      get path, headers: { "X-Organization-Id" => other_org.id.to_s }
      expect(response).to have_http_status(:forbidden)

      get "/api/v1/admin/organizations/0/entitlements"
      expect(response).to have_http_status(:not_found)

      get "/api/v1/admin/organizations/9223372036854775808/entitlements"
      expect(response).to have_http_status(:not_found)

      [ manager, accountant, create(:user, company: company, role: :tax_only), create(:user, company: company, role: :client) ].each do |user|
        sign_in(user)
        get path
        expect(response).to have_http_status(:forbidden), user.role
      end
    end

    it "refuses View-As" do
      sign_in(org_admin)
      allow(Current).to receive(:view_as_grant).and_return(instance_double(ViewAsGrant, company_id: company.id))
      get path
      expect(response).to have_http_status(:forbidden)
    end
  end

  describe "GET /api/v1/admin/companies/:id/entitlements" do
    let(:path) { "/api/v1/admin/companies/#{company.id}/entitlements" }

    it "returns the legacy advisory state for an unassigned company" do
      sign_in(manager)
      get path
      expect(response).to have_http_status(:ok), response.body
      expect_no_store
      expect(response.parsed_body).to include("company_id" => company.id, "legacy" => true, "plan_key" => nil,
        "enforcement_mode" => "advisory", "module_keys" => %w[core.payroll], "payer_type" => nil)
    end

    it "returns the tier, add-ons, payer, enforcement and effective modules" do
      assign_plans!
      sign_in(org_admin)
      get path
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body).to include(
        "plan_key" => "portals_hr", "plan_label" => "Portals & HR", "addon_module_keys" => %w[company.website],
        "payer_type" => "client", "enforcement_mode" => "enforced", "organization_enforcement_mode" => "enforced",
        "module_keys" => %w[core.payroll company.portals_and_hr company.website],
        "organization_module_keys" => %w[org.firm_ops org.website], "limits" => { "custom_domain_limit" => 1 }
      )
    end

    it "authorizes a delegated client-management accountant against the URL company, not the workspace header" do
      create(:company_assignment, company: company, user: accountant)
      create(:company_assignment, company: second_company, user: accountant, client_management: true, granted_by: org_admin)
      sign_in(accountant)

      get "/api/v1/admin/companies/#{second_company.id}/entitlements"
      expect(response).to have_http_status(:ok), response.body

      get path
      expect(response).to have_http_status(:forbidden)

      get path, headers: { "X-Company-Id" => second_company.id.to_s }
      expect(response).to have_http_status(:not_found)
    end

    it "hides other organizations' companies" do
      sign_in(org_admin)
      get "/api/v1/admin/companies/#{other_company.id}/entitlements"
      expect(response).to have_http_status(:not_found)
      expect_no_store
    end

    it "lets a super admin read any company" do
      sign_in(super_admin)
      get "/api/v1/admin/companies/#{other_company.id}/entitlements"
      expect(response).to have_http_status(:ok)
    end

    it "reports a practice copy as holding no entitlements" do
      practice = create(:company, organization: organization, payroll_environment: "migration_rehearsal",
        test_workspace_purpose: "sandbox", migration_source_company: company, migration_rehearsal_status: "ready")
      sign_in(org_admin)
      get "/api/v1/admin/companies/#{practice.id}/entitlements"
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body).to include("practice_copy" => true, "legacy" => false, "module_keys" => [])
    end

    it "returns 409 when a live-home admin requests a preparing practice copy by URL" do
      preparing = create(:company, organization: organization, payroll_environment: "migration_rehearsal",
        test_workspace_purpose: "sandbox", migration_source_company: company, migration_rehearsal_status: "pending")
      sign_in(org_admin)
      get "/api/v1/admin/companies/#{preparing.id}/entitlements"
      expect(response).to have_http_status(:conflict), response.body
      expect(response.parsed_body["error"]).to include("still being prepared")
    end

    it "allows an admin whose home company is a preparing practice copy to read a live company by URL" do
      preparing = create(:company, organization: organization, payroll_environment: "migration_rehearsal",
        test_workspace_purpose: "sandbox", migration_source_company: company, migration_rehearsal_status: "pending")
      practice_home_admin = create(:user, company: preparing, role: :org_admin)
      sign_in(practice_home_admin)
      get path
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body).to include("company_id" => company.id, "practice_copy" => false)
    end
  end
end
