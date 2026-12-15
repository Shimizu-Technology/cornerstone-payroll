# frozen_string_literal: true

require "rails_helper"

# p2.ux.3c: the active Tax staff directory every Tax staff role reads for
# preparer and reviewer pickers, with only id, name and tax_role.
RSpec.describe "Api::V1::TaxPractice::StaffMembers", type: :request do
  let(:organization) { create(:organization) }
  let(:other_org) { create(:organization) }
  let(:company) { create(:company, organization: organization) }
  let(:tax_admin) do
    create(:user, organization: organization, company: company, role: :org_admin, name: "Zed Admin", clerk_id: "user_tsm_admin")
  end
  let(:tax_only) do
    create(:user, organization: organization, company: nil, role: :tax_only, name: "Ann Preparer", clerk_id: "user_tsm_tax_only")
  end
  let(:path) { "/api/v1/tax_practice/staff_members" }

  around do |example|
    original = ENV.fetch("REQUIRE_MFA", nil)
    ENV["REQUIRE_MFA"] = "false"
    example.run
  ensure
    original.nil? ? ENV.delete("REQUIRE_MFA") : ENV["REQUIRE_MFA"] = original
  end

  before do
    RlsDatabase.reset_isolated_runtime_cache!
    workspace_on!
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  def sign_in(user)
    payload = { "sub" => user.clerk_id, "iat" => Time.current.to_i, "fva" => [ 0, 0 ],
                "two_factor_enabled" => true, "sid" => "sess_tsm" }
    allow_any_instance_of(Api::V1::TaxPractice::BaseController).to receive(:verify_clerk_token).and_return(payload)
    { "Authorization" => "Bearer fake.jwt.token" }
  end

  def grant!(user, tax_role: "employee", org: organization)
    TenantScope.as_system(reason: "Spec Tax grant") do
      TaxStaffAccessGrant.create!(organization: org, user: user, tax_role: tax_role, status: "active", granted_at: Time.current)
    end
  end

  def revoke!(grant)
    TenantScope.as_system(reason: "Spec revoke Tax grant") do
      grant.update!(status: "revoked", revoked_at: Time.current, revocation_reason: "Spec")
    end
  end

  def workspace_on!(org = organization)
    TenantScope.as_system(reason: "Spec workspace switch") do
      OrganizationModuleSwitch.create!(organization: org, key: OrganizationModuleSwitch::TAX_PRACTICE_WORKSPACE_KEY,
        turned_on_at: Time.current)
    end
  end

  def tax_entries
    TenantScope.as_tax_system(reason: "Read spec Tax audit entries", actor: "spec") do
      TaxAuditLog.where.not(event_category: "system_scope").order(:id).to_a
    end
  end

  it "lists active Tax staff by name with only id, name and tax_role for a Tax admin, and audits the read" do
    grant!(tax_admin, tax_role: "admin")
    grant!(tax_only)

    get path, headers: sign_in(tax_admin)

    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body["staff_members"]).to eq([
      { "id" => tax_only.id, "name" => "Ann Preparer", "tax_role" => "employee" },
      { "id" => tax_admin.id, "name" => "Zed Admin", "tax_role" => "admin" }
    ])
    expect(tax_entries.last).to have_attributes(actor_user_id: tax_admin.id, outcome: "success", event_category: "read",
      action: "api/v1/tax_practice/staff_members#index", http_status: 200, resource_type: "TaxStaffAccessGrant")
    expect(tax_entries.last.metadata).to include("result_count" => 2)
  end

  it "serves a non-admin tax_only staff member the whole firm list" do
    grant!(tax_admin, tax_role: "admin")
    grant!(tax_only)

    get path, headers: sign_in(tax_only)

    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body["staff_members"].map { |row| row["id"] }).to eq([ tax_only.id, tax_admin.id ])
  end

  it "leaves out other organizations' staff, revoked grants, inactive users and users without a grant" do
    grant!(tax_only)
    outsider = create(:user, organization: other_org, company: nil, role: :tax_only, name: "Out Sider", clerk_id: "user_tsm_out")
    workspace_on!(other_org)
    grant!(outsider, org: other_org)
    revoked = create(:user, organization: organization, company: nil, role: :tax_only, name: "Rev Oked", clerk_id: "user_tsm_rev")
    revoke!(grant!(revoked))
    inactive = create(:user, organization: organization, company: nil, role: :tax_only, name: "In Active", clerk_id: "user_tsm_ina")
    grant!(inactive)
    inactive.update!(active: false)
    create(:user, organization: organization, company: company, role: :admin, name: "No Grant", clerk_id: "user_tsm_none")

    get path, headers: sign_in(tax_only)

    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body["staff_members"].map { |row| row["id"] }).to eq([ tax_only.id ])
  end

  it "refuses another organization's X-Organization-Id" do
    grant!(tax_only)
    workspace_on!(other_org)

    get path, headers: sign_in(tax_only).merge("X-Organization-Id" => other_org.id.to_s)

    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body).to include("code" => "organization_forbidden")
  end

  it "refuses a staff member whose grant was revoked" do
    revoke!(grant!(tax_only))

    get path, headers: sign_in(tax_only)

    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body).to include("code" => "tax_grant_required")
  end

  it "refuses an unauthenticated request" do
    get path

    expect(response).to have_http_status(:unauthorized)
  end
end
