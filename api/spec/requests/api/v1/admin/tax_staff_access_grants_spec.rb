# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Api::V1::Admin::TaxStaffAccessGrants", type: :request do
  let(:organization) { create(:organization, name: "Cornerstone Firm") }
  let(:other_org) { create(:organization, name: "Other Firm") }
  let(:company) { create(:company, organization: organization) }
  let(:other_company) { create(:company, organization: other_org) }

  let(:org_admin) { create(:user, organization: organization, company: company, role: :org_admin) }
  let(:super_admin) { create(:user, organization: organization, company: company, role: :super_admin) }
  let(:manager) { create(:user, organization: organization, company: company, role: :manager) }
  let(:accountant) { create(:user, organization: organization, company: company, role: :accountant) }
  let(:client_user) { create(:user, organization: organization, company: company, role: :client) }
  let(:portal_employee) { create(:user, organization: organization, company: company, role: :portal_employee) }
  let(:tax_only_user) { create(:user, organization: organization, company: company, role: :tax_only, clerk_id: "user_tax_only_1") }
  let(:other_org_user) { create(:user, organization: other_org, company: other_company, role: :tax_only) }

  let(:actor) { org_admin }

  before do
    allow_any_instance_of(ApplicationController).to receive(:auth_disabled?).and_return(true)
    allow_any_instance_of(ApplicationController).to receive(:current_user).and_return(actor)
  end

  describe "authorization" do
    it "denies managers, accountants, clients, portal_employees, and tax_only users" do
      [ manager, accountant, client_user, portal_employee, tax_only_user ].each do |denied_user|
        allow_any_instance_of(ApplicationController).to receive(:current_user).and_return(denied_user)

        get "/api/v1/admin/tax_staff_access_grants"
        expect(response).to have_http_status(:forbidden), "expected 403 for #{denied_user.role}"

        post "/api/v1/admin/tax_staff_access_grants", params: { user_id: tax_only_user.id, tax_role: "employee" }
        expect(response).to have_http_status(:forbidden), "expected 403 on create for #{denied_user.role}"
      end
    end

    it "refuses requests while viewing as another user" do
      grant = instance_double(ViewAsGrant, company_id: company.id)
      allow(Current).to receive(:view_as_grant).and_return(grant)

      get "/api/v1/admin/tax_staff_access_grants"
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("view_as_forbidden")
    end

    it "refuses writes during WriteMaintenance" do
      allow(WriteMaintenance).to receive(:enabled?).and_return(true)

      post "/api/v1/admin/tax_staff_access_grants", params: { user_id: tax_only_user.id, tax_role: "admin" }
      expect(response).to have_http_status(:service_unavailable)
    end
  end

  describe "grant lifecycle and auditing" do
    it "grants, lists, updates, and revokes a grant with AuditLog entries" do
      post "/api/v1/admin/tax_staff_access_grants", params: {
        user_id: tax_only_user.id,
        tax_role: "employee",
        tax_user_id: 901,
        metadata: { ticket: "p-tax-staff-1.01" }
      }
      expect(response).to have_http_status(:created)
      grant_id = response.parsed_body.dig("data", "id")
      expect(response.parsed_body.dig("data", "tax_role")).to eq("employee")
      expect(response.parsed_body.dig("data", "status")).to eq("active")
      expect(AuditLog.where(action: "tax_staff_access_grants#granted", record_id: grant_id)).to exist

      # Duplicate active grant returns 409 conflict.
      post "/api/v1/admin/tax_staff_access_grants", params: {
        user_id: tax_only_user.id,
        tax_role: "admin"
      }
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("active_grant_exists")

      # List returns the grant and org switch state (OFF by default).
      get "/api/v1/admin/tax_staff_access_grants"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["tax_staff_shared_login_enabled"]).to be(false)
      expect(response.parsed_body.fetch("data").pluck("id")).to include(grant_id)

      # Update tax_role.
      patch "/api/v1/admin/tax_staff_access_grants/#{grant_id}", params: { tax_role: "admin", tax_user_id: 902 }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("data", "tax_role")).to eq("admin")
      expect(response.parsed_body.dig("data", "tax_user_id")).to eq(902)
      expect(AuditLog.where(action: "tax_staff_access_grants#updated", record_id: grant_id)).to exist

      # Revoke.
      post "/api/v1/admin/tax_staff_access_grants/#{grant_id}/revoke", params: { revocation_reason: "Completed seasonal engagement" }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("data", "status")).to eq("revoked")
      expect(response.parsed_body.dig("data", "revocation_reason")).to eq("Completed seasonal engagement")
      expect(AuditLog.where(action: "tax_staff_access_grants#revoked", record_id: grant_id)).to exist

      # Revoking again or updating a revoked grant fails with 422.
      post "/api/v1/admin/tax_staff_access_grants/#{grant_id}/revoke"
      expect(response).to have_http_status(:unprocessable_content)
      patch "/api/v1/admin/tax_staff_access_grants/#{grant_id}", params: { tax_role: "employee" }
      expect(response).to have_http_status(:unprocessable_content)
    end

    it "prevents cross-organization grant creation and cross-organization access" do
      post "/api/v1/admin/tax_staff_access_grants", params: {
        user_id: other_org_user.id,
        tax_role: "employee"
      }
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["code"]).to eq("cross_organization_user")

      get "/api/v1/admin/tax_staff_access_grants", params: { organization_id: other_org.id }
      expect(response).to have_http_status(:forbidden)
    end
  end

  describe "isolation between Tax grants and Payroll roles / employee links" do
    it "leaves Payroll roles, company assignments, and employee links intact when revoking a Tax grant" do
      dual_user = create(:user, organization: organization, company: company, role: :accountant)
      assignment = create(:company_assignment, user: dual_user, company: company)
      emp = create(:employee, company: company)
      link = EmployeeAccountLink.create!(user: dual_user, company: company, employee: emp, status: "active", activated_at: 1.day.ago)

      post "/api/v1/admin/tax_staff_access_grants", params: { user_id: dual_user.id, tax_role: "employee" }
      expect(response).to have_http_status(:created)
      grant_id = response.parsed_body.dig("data", "id")

      post "/api/v1/admin/tax_staff_access_grants/#{grant_id}/revoke", params: { revocation_reason: "Tax-only revoke" }
      expect(response).to have_http_status(:ok)

      expect(dual_user.reload.role).to eq("accountant")
      expect(dual_user.active?).to be(true)
      expect(assignment.reload).to be_persisted
      expect(link.reload).to be_active
    end

    it "leaves an active Tax grant intact when changing a Payroll staff user to tax_only while granting zero Payroll access" do
      staff = create(:user, organization: organization, company: company, role: :accountant, clerk_id: "user_dual_to_tax")
      grant = TaxStaffAccessGrant.create!(
        organization: organization,
        user: staff,
        tax_role: "admin",
        status: "active",
        granted_by: org_admin,
        granted_at: Time.current
      )

      patch "/api/v1/admin/users/#{staff.id}", params: { user: { role: "tax_only" } }
      expect(response).to have_http_status(:ok)

      staff.reload
      expect(staff.role).to eq("tax_only")
      expect(staff.accessible_company_ids).to eq([])
      expect(staff.staff_member?).to be(false)
      expect(StaffRolePolicy.capabilities_for(staff)).to eq([])
      expect(grant.reload).to be_active

      # tax_only user can read /api/v1/auth/me with zero company/employee/pay details,
      # and is denied 403 on Payroll admin and client endpoints.
      allow_any_instance_of(ApplicationController).to receive(:current_user).and_return(staff)

      get "/api/v1/auth/me"
      expect(response).to have_http_status(:ok)
      body = response.parsed_body
      expect(body["roles"]).to eq("staff" => false, "client" => false, "employee_links_count" => 0, "tax_staff" => true)
      expect(body["user"]).to include(
        "role" => "tax_only",
        "company_id" => nil,
        "company_name" => nil,
        "home_company_id" => nil,
        "assigned_company_ids" => [],
        "capabilities" => [],
        "company_capabilities" => {}
      )
      expect(body["features"]).to be_nil

      get "/api/v1/admin/employees"
      expect(response).to have_http_status(:forbidden)

      get "/api/v1/client/employees"
      expect(response).to have_http_status(:forbidden)

      get "/api/v1/companies"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["companies"]).to eq([])
    end
  end
end
