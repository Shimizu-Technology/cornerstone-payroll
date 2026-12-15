# frozen_string_literal: true

require "rails_helper"

# p2.03 (#970): every path that creates, invites, updates or revokes a Tax
# staff grant is limited to org_admin and super_admin with a fresh second
# factor whatever REQUIRE_MFA says; standalone tax_only staff have no Payroll
# company and are refused on Payroll routes.
RSpec.describe "Tax staff access hardening", type: :request do
  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization) }
  let(:org_admin) { create(:user, organization: organization, company: company, role: :org_admin, clerk_id: "user_hard_org_admin") }
  let(:super_admin) { create(:user, organization: organization, company: company, role: :super_admin, clerk_id: "user_hard_super") }
  let(:payroll_admin) { create(:user, organization: organization, company: company, role: :admin, clerk_id: "user_hard_admin") }
  let(:target) { create(:user, organization: organization, company: company, role: :accountant) }

  around do |example|
    original = ENV.fetch("REQUIRE_MFA", nil)
    ENV["REQUIRE_MFA"] = "false"
    example.run
  ensure
    original.nil? ? ENV.delete("REQUIRE_MFA") : ENV["REQUIRE_MFA"] = original
  end

  before do
    allow_any_instance_of(PayrollInvitation).to receive(:send_invite).and_return({ success: true })
  end

  def sign_in(user, fva: [ 0, 0 ], two_factor_enabled: true, act: nil)
    allow_any_instance_of(ApplicationController).to receive(:auth_disabled?).and_return(false)
    payload = { "sub" => user.clerk_id, "iat" => Time.current.to_i, "fva" => fva, "two_factor_enabled" => two_factor_enabled }
    payload["act"] = act if act
    allow_any_instance_of(ApplicationController).to receive(:verify_clerk_token).and_return(payload)
    { "Authorization" => "Bearer fake.jwt.token" }
  end

  def existing_grant(user = target, tax_role: "employee")
    TenantScope.as_system(reason: "Spec Tax grant") do
      TaxStaffAccessGrant.create!(organization: organization, user: user, tax_role: tax_role, status: "active", granted_at: Time.current)
    end
  end

  def grant_paths(grant)
    [
      [ :post, "/api/v1/admin/tax_staff_access_grants", { user_id: target.id, tax_role: "employee" } ],
      [ :post, "/api/v1/admin/tax_staff_access_grants/invite", { email: "new-tax@example.com", tax_role: "employee", tax_user_id: 7001 } ],
      [ :patch, "/api/v1/admin/tax_staff_access_grants/#{grant.id}", { tax_role: "admin" } ],
      [ :post, "/api/v1/admin/tax_staff_access_grants/#{grant.id}/revoke", { revocation_reason: "Done" } ],
      [ :post, "/api/v1/admin/users", { user: { email: "tax-new@example.com", name: "Tax New", role: "tax_only", tax_role: "employee", tax_user_id: 7002 } } ],
      [ :patch, "/api/v1/admin/users/#{grant.user_id}", { user: { name: grant.user.name }, tax_staff_access_grant: { tax_role: "admin" } } ]
    ]
  end

  def grant_count
    TenantScope.as_system(reason: "Spec grant count") { TaxStaffAccessGrant.count }
  end

  it "refuses a plain Payroll admin on every grant create, invite, update and revoke path, even with a fresh second factor" do
    grant = existing_grant(create(:user, organization: organization, company: company, role: :manager))
    headers = sign_in(payroll_admin)
    before_count = grant_count

    grant_paths(grant).each do |verb, path, params|
      public_send(verb, path, params: params, headers: headers, as: :json)
      expect(response).to have_http_status(:forbidden), "expected 403 for #{verb} #{path}: #{response.body}"
    end
    expect(grant_count).to eq(before_count)
    expect(grant.reload).to have_attributes(status: "active", tax_role: "employee")
    expect(User.exists?(email: %w[new-tax@example.com tax-new@example.com])).to be(false)
  end

  it "requires an org_admin's fresh second factor on every grant path, whatever REQUIRE_MFA says" do
    grant = existing_grant(create(:user, organization: organization, company: company, role: :manager))

    { [ 0, 30 ] => "reverification-error", [ 0, -1 ] => MfaPolicy::ENROLLMENT_REQUIRED_CODE }.each do |fva, expected|
      headers = sign_in(org_admin, fva: fva, two_factor_enabled: fva.last >= 0)
      grant_paths(grant).each do |verb, path, params|
        public_send(verb, path, params: params, headers: headers, as: :json)
        expect(response).to have_http_status(:forbidden), "expected 403 for #{verb} #{path}"
        body = response.parsed_body
        actual = body["code"] || body.dig("clerk_error", "reason")
        expect(actual).to eq(expected), "#{verb} #{path}: #{response.body}"
      end
    end

    headers = sign_in(org_admin, act: { "sub" => "user_support" })
    post "/api/v1/admin/tax_staff_access_grants", params: { user_id: target.id, tax_role: "employee" }, headers: headers, as: :json
    expect(response).to have_http_status(:forbidden)
    expect(grant.reload.status).to eq("active")
  end

  it "lets an org_admin and a super_admin with a fresh second factor manage grants" do
    post "/api/v1/admin/tax_staff_access_grants", params: { user_id: target.id, tax_role: "employee" },
      headers: sign_in(org_admin), as: :json
    expect(response).to have_http_status(:created), response.body
    grant_id = response.parsed_body.dig("data", "id")

    patch "/api/v1/admin/tax_staff_access_grants/#{grant_id}", params: { tax_role: "admin" }, headers: sign_in(super_admin), as: :json
    expect(response).to have_http_status(:ok), response.body

    post "/api/v1/admin/tax_staff_access_grants/#{grant_id}/revoke", params: { revocation_reason: "Season over" },
      headers: sign_in(org_admin), as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("data", "status")).to eq("revoked")
  end

  it "creates a standalone tax_only login with no Payroll company and refuses it on Payroll routes" do
    post "/api/v1/admin/users", params: {
      user: { email: "standalone-tax@example.com", name: "Standalone Tax", role: "tax_only", tax_role: "employee", tax_user_id: 7003 }
    }, headers: sign_in(org_admin), as: :json
    expect(response).to have_http_status(:created), response.body

    user = User.find_by!(email: "standalone-tax@example.com")
    expect(user).to have_attributes(role: "tax_only", company_id: nil, organization_id: organization.id)
    expect(user.accessible_company_ids).to eq([])
    expect(TaxStaffAccessGrant.active_for_user?(user)).to be(true)

    user.update!(clerk_id: "user_standalone_tax", invitation_status: "accepted")
    tax_headers = sign_in(user)
    get "/api/v1/auth/me", headers: tax_headers
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("user", "company_id")).to be_nil

    [ "/api/v1/admin/employees", "/api/v1/admin/users", "/api/v1/admin/pay_periods", "/api/v1/admin/companies" ].each do |path|
      get path, headers: tax_headers.merge("X-Company-Id" => company.id.to_s)
      expect(response.status).to eq(403), "expected 403 on #{path}, got #{response.status}"
    end
    get "/api/v1/companies", headers: tax_headers
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body).to include("code" => "tax_only_payroll_forbidden")
  end

  it "refuses a Tax grant for an employee-app login" do
    employee_login = create(:user, organization: organization, company: company, role: :portal_employee)
    post "/api/v1/admin/tax_staff_access_grants", params: { user_id: employee_login.id, tax_role: "employee" },
      headers: sign_in(org_admin), as: :json
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["code"]).to eq("role_not_eligible")
  end

  it "gives a standalone tax_only login a home company when it moves to a Payroll role" do
    standalone = create(:user, organization: organization, company: nil, role: :tax_only)
    existing_grant(standalone)
    other_company = create(:company)
    headers = sign_in(org_admin)

    patch "/api/v1/admin/users/#{standalone.id}", params: { user: { role: "admin" } }, headers: headers, as: :json
    expect(response).to have_http_status(:unprocessable_content), response.body
    expect(response.parsed_body["code"]).to eq("home_company_required")

    patch "/api/v1/admin/users/#{standalone.id}", params: { user: { role: "admin", company_id: other_company.id } },
      headers: headers, as: :json
    expect(response).to have_http_status(:unprocessable_content)
    expect(standalone.reload).to have_attributes(role: "tax_only", company_id: nil)

    patch "/api/v1/admin/users/#{standalone.id}", params: { user: { role: "admin", company_id: company.id } },
      headers: headers, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(standalone.reload).to have_attributes(role: "admin", company_id: company.id)
  end

  it "creates a standalone tax_only login through the grant invite with no Payroll company" do
    post "/api/v1/admin/tax_staff_access_grants/invite", params: { email: "invite-tax@example.com", tax_role: "admin", tax_user_id: 7004 },
      headers: sign_in(org_admin)
    expect(response).to have_http_status(:created), response.body
    expect(User.find_by!(email: "invite-tax@example.com").company_id).to be_nil
  end
end
