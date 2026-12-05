# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Api::V1::Admin::CompanyAssignments", type: :request do
  let!(:organization) { create(:organization, name: "Staff Firm") }
  let!(:staff_company) { create(:company, organization: organization, name: "Staff HQ") }
  let!(:client_company) { create(:company, organization: organization, name: "Accessible Client") }
  let!(:other_company) { create(:company, organization: organization, name: "Second Client") }
  let!(:switched_staff_company) { create(:company, organization: organization, name: "Switched Staff HQ") }
  let!(:foreign_organization) { create(:organization, name: "Foreign Firm") }

  let!(:admin_user) do
    User.create!(
      company: staff_company,
      organization: organization,
      email: "assignment-admin@example.com",
      name: "Assignment Admin",
      role: "admin",
      active: true
    )
  end

  let!(:managed_user) do
    User.create!(
      company: staff_company,
      organization: organization,
      email: "assignment-user@example.com",
      name: "Managed User",
      role: "accountant",
      active: true
    )
  end

  let!(:foreign_staff_company) { create(:company, organization: foreign_organization, name: "Foreign Staff HQ") }
  let!(:foreign_client_company) { create(:company, organization: foreign_organization, name: "Foreign Client") }
  let!(:super_admin_user) do
    User.create!(
      company: staff_company,
      organization: organization,
      email: "assignment-super-admin@example.com",
      name: "Assignment Super Admin",
      role: "super_admin",
      active: true
    )
  end
  let!(:foreign_user) do
    User.create!(
      company: foreign_staff_company,
      organization: foreign_organization,
      email: "foreign-assignment-user@example.com",
      name: "Foreign User",
      role: "admin",
      active: true
    )
  end
  let!(:switched_managed_user) do
    User.create!(
      company: switched_staff_company,
      organization: organization,
      email: "switched-assignment-user@example.com",
      name: "Switched User",
      role: "accountant",
      active: true
    )
  end
  let!(:employee_user) do
    User.create!(
      company: staff_company,
      organization: organization,
      email: "assignment-employee@example.com",
      name: "Employee User",
      role: "employee",
      active: true
    )
  end

  let!(:admin_access_assignment) { CompanyAssignment.create!(user: admin_user, company: client_company) }
  let!(:managed_assignment) { CompanyAssignment.create!(user: managed_user, company: client_company) }
  let!(:foreign_assignment) { CompanyAssignment.create!(user: foreign_user, company: foreign_client_company) }
  let!(:switched_assignment) { CompanyAssignment.create!(user: switched_managed_user, company: client_company) }
  let!(:employee_assignment) { CompanyAssignment.create!(user: employee_user, company: client_company) }

  before do
    allow_any_instance_of(Api::V1::Admin::CompanyAssignmentsController).to receive(:current_user).and_return(admin_user)
    allow_any_instance_of(Api::V1::Admin::CompanyAssignmentsController).to receive(:current_user_id).and_return(admin_user.id)
  end

  describe "GET /api/v1/admin/company_assignments" do
    it "does not leak assignments for users in other staff companies" do
      get "/api/v1/admin/company_assignments", params: { user_id: managed_user.id }

      expect(response).to have_http_status(:ok)
      data = response.parsed_body.fetch("data")
      expect(data.map { |row| row.fetch("id") }).to eq([ managed_assignment.id ])
      expect(data.map { |row| row.fetch("user_id") }).not_to include(foreign_user.id)
      expect(data.map { |row| row.fetch("user_id") }).not_to include(employee_user.id)
    end

    it "keeps admins scoped to their staff company even when switched to another client" do
      allow_any_instance_of(Api::V1::Admin::CompanyAssignmentsController).to receive(:current_company_id).and_return(switched_staff_company.id)

      get "/api/v1/admin/company_assignments", params: { user_id: managed_user.id }

      expect(response).to have_http_status(:ok)
      data = response.parsed_body.fetch("data")
      expect(data.map { |row| row.fetch("id") }).to eq([ managed_assignment.id ])
      expect(data.map { |row| row.fetch("user_id") }).not_to include(switched_managed_user.id)
    end
  end

  describe "DELETE /api/v1/admin/company_assignments/:id" do
    it "rejects deleting an assignment outside the caller's scoped users" do
      expect {
        delete "/api/v1/admin/company_assignments/#{foreign_assignment.id}"
      }.not_to change(CompanyAssignment, :count)

      expect(response).to have_http_status(:not_found)
    end

    it "revokes CompanyStaffAccess and ClientInboxQuery access after deleting a staff user's last explicit home-company grant while keeping legacy zero-grant users working" do
      home_staff = User.create!(
        company: staff_company,
        organization: organization,
        email: "home-grant-manager@example.com",
        name: "Home Grant Manager",
        role: "manager",
        active: true
      )
      legacy_staff = User.create!(
        company: staff_company,
        organization: organization,
        email: "legacy-zero-grant-manager@example.com",
        name: "Legacy Manager",
        role: "manager",
        active: true
      )
      home_assignment = CompanyAssignment.create!(user: home_staff, company: staff_company)

      expect(CompanyStaffAccess.active_staff_for_company?(user_id: home_staff.id, company: staff_company)).to be(true)
      expect(ClientInboxQuery.new(user: home_staff).companies.pluck(:id)).to include(staff_company.id)

      delete "/api/v1/admin/company_assignments/#{home_assignment.id}"

      expect(response).to have_http_status(:no_content)
      expect(home_staff.reload.explicit_company_assignments?).to be(true)
      expect(home_staff.company_assignments).to be_empty
      expect(CompanyStaffAccess.active_staff_for_company?(user_id: home_staff.id, company: staff_company)).to be(false)
      expect(ClientInboxQuery.new(user: home_staff).companies.pluck(:id)).not_to include(staff_company.id)

      # Legacy staff user who has never had any explicit grant still retains home-company access.
      expect(legacy_staff.explicit_company_assignments?).to be(false)
      expect(CompanyStaffAccess.active_staff_for_company?(user_id: legacy_staff.id, company: staff_company)).to be(true)
      expect(ClientInboxQuery.new(user: legacy_staff).companies.pluck(:id)).to include(staff_company.id)
    end

    it "preserves legacy home-company access when deleting a temporary practice-copy assignment" do
      sandbox = create(
        :company,
        organization: organization,
        payroll_environment: "migration_rehearsal",
        migration_source_company: staff_company,
        migration_rehearsal_status: "ready",
        test_workspace_purpose: "sandbox",
        test_workspace_expires_at: 1.day.from_now
      )
      sandbox_staff = User.create!(
        company: staff_company,
        organization: organization,
        email: "delete-sandbox-only-accountant@example.com",
        name: "Sandbox Accountant",
        role: "accountant",
        active: true
      )
      sandbox_assignment = CompanyAssignment.create!(
        user: sandbox_staff,
        company: sandbox,
        workspace_access_level: "operator",
        expires_at: 1.hour.from_now
      )

      delete "/api/v1/admin/company_assignments/#{sandbox_assignment.id}"

      expect(response).to have_http_status(:no_content)
      expect(sandbox_staff.reload.explicit_company_assignments?).to be(false)
      expect(CompanyStaffAccess.active_staff_for_company?(user_id: sandbox_staff.id, company: staff_company)).to be(true)
      expect(ClientInboxQuery.new(user: sandbox_staff).companies.pluck(:id)).to include(staff_company.id)
    end

    it "revokes ordinary company-scoped admin payroll endpoint access immediately after deleting the last home-company grant" do
      home_staff = User.create!(
        company: staff_company,
        organization: organization,
        email: "delete-endpoint-revoked-accountant@example.com",
        name: "Endpoint Accountant",
        role: "accountant",
        active: true
      )
      legacy_staff = User.create!(
        company: staff_company,
        organization: organization,
        email: "delete-endpoint-legacy-accountant@example.com",
        name: "Legacy Endpoint Accountant",
        role: "accountant",
        active: true
      )
      home_assignment = CompanyAssignment.create!(user: home_staff, company: staff_company)
      headers = { "X-Company-Id" => staff_company.id.to_s }

      allow_any_instance_of(ApplicationController).to receive(:auth_disabled?).and_return(true)
      allow_any_instance_of(Api::V1::Admin::EmployeesController).to receive(:current_user) { User.find(home_staff.id) }
      allow_any_instance_of(Api::V1::Admin::PayPeriodsController).to receive(:current_user) { User.find(home_staff.id) }

      get "/api/v1/admin/employees", headers: headers
      expect(response).to have_http_status(:ok), response.body
      get "/api/v1/admin/pay_periods", headers: headers
      expect(response).to have_http_status(:ok), response.body

      delete "/api/v1/admin/company_assignments/#{home_assignment.id}"
      expect(response).to have_http_status(:no_content)

      get "/api/v1/admin/employees", headers: headers
      expect(response).to have_http_status(:forbidden), response.body
      get "/api/v1/admin/pay_periods", headers: headers
      expect(response).to have_http_status(:forbidden), response.body

      # Without X-Company-Id header, enforce_company_access! also denies the revoked staff user.
      get "/api/v1/admin/employees"
      expect(response).to have_http_status(:forbidden), response.body

      # Legacy staff user with zero grants ever created still accesses home company.
      allow_any_instance_of(Api::V1::Admin::EmployeesController).to receive(:current_user) { User.find(legacy_staff.id) }
      get "/api/v1/admin/employees", headers: headers
      expect(response).to have_http_status(:ok), response.body
    end
  end

  describe "PUT /api/v1/admin/company_assignments/bulk_update" do
    it "allows admins to assign any payroll client they can access globally" do
      put "/api/v1/admin/company_assignments/bulk_update",
        params: { user_id: managed_user.id, company_ids: [ other_company.id ] }

      expect(response).to have_http_status(:ok)
      expect(managed_user.company_assignments.reload.map(&:company_id)).to eq([ other_company.id ])
    end

    it "rejects assignment writes for employee users" do
      expect {
        put "/api/v1/admin/company_assignments/bulk_update",
          params: { user_id: employee_user.id, company_ids: [ other_company.id ] }
      }.not_to change { employee_user.company_assignments.reload.map(&:company_id) }

      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body.fetch("error")).to eq("User not found")
    end

    it "prevents super admins from assigning a user to another organization's client" do
      allow_any_instance_of(Api::V1::Admin::CompanyAssignmentsController).to receive(:current_user).and_return(super_admin_user)
      allow_any_instance_of(Api::V1::Admin::CompanyAssignmentsController).to receive(:current_user_id).and_return(super_admin_user.id)

      expect {
        put "/api/v1/admin/company_assignments/bulk_update",
          params: { user_id: managed_user.id, company_ids: [ foreign_client_company.id ] }
      }.not_to change { managed_user.company_assignments.reload.map(&:company_id) }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to eq("Company must belong to the user's organization")
    end

    it "grants operator access when staff are assigned to a test workspace" do
      workspace = create(
        :company,
        organization: organization,
        payroll_environment: "migration_rehearsal",
        test_workspace_purpose: "training_replay",
        migration_source_company: client_company,
        migration_rehearsal_status: "ready"
      )

      put "/api/v1/admin/company_assignments/bulk_update",
        params: { user_id: managed_user.id, company_ids: [ workspace.id ] }

      expect(response).to have_http_status(:ok)
      assignment = managed_user.company_assignments.reload.sole
      expect(assignment).to have_attributes(
        company_id: workspace.id,
        workspace_access_level: "operator",
        granted_by_id: admin_user.id
      )
      expect(response.parsed_body.dig("data", 0)).to include(
        "test_workspace" => true,
        "workspace_access_level" => "operator"
      )
    end

    it "revokes CompanyStaffAccess and ClientInboxQuery access when bulk_update clears a staff user's last explicit home-company grant" do
      home_staff = User.create!(
        company: staff_company,
        organization: organization,
        email: "bulk-clear-manager@example.com",
        name: "Bulk Clear Manager",
        role: "manager",
        active: true
      )
      CompanyAssignment.create!(user: home_staff, company: staff_company)

      expect(CompanyStaffAccess.active_staff_for_company?(user_id: home_staff.id, company: staff_company)).to be(true)
      expect(ClientInboxQuery.new(user: home_staff).companies.pluck(:id)).to include(staff_company.id)

      put "/api/v1/admin/company_assignments/bulk_update",
        params: { user_id: home_staff.id, company_ids: [] }

      expect(response).to have_http_status(:ok)
      expect(home_staff.reload.explicit_company_assignments?).to be(true)
      expect(home_staff.company_assignments).to be_empty
      expect(CompanyStaffAccess.active_staff_for_company?(user_id: home_staff.id, company: staff_company)).to be(false)
      expect(ClientInboxQuery.new(user: home_staff).companies.pluck(:id)).not_to include(staff_company.id)
    end

    it "revokes ordinary company-scoped admin payroll endpoint access immediately after bulk_update clears the last home-company grant" do
      home_staff = User.create!(
        company: staff_company,
        organization: organization,
        email: "bulk-endpoint-revoked-manager@example.com",
        name: "Bulk Endpoint Manager",
        role: "manager",
        active: true
      )
      CompanyAssignment.create!(user: home_staff, company: staff_company)
      headers = { "X-Company-Id" => staff_company.id.to_s }

      allow_any_instance_of(ApplicationController).to receive(:auth_disabled?).and_return(true)
      allow_any_instance_of(Api::V1::Admin::EmployeesController).to receive(:current_user) { User.find(home_staff.id) }
      allow_any_instance_of(Api::V1::Admin::PayPeriodsController).to receive(:current_user) { User.find(home_staff.id) }

      get "/api/v1/admin/employees", headers: headers
      expect(response).to have_http_status(:ok), response.body
      get "/api/v1/admin/pay_periods", headers: headers
      expect(response).to have_http_status(:ok), response.body

      put "/api/v1/admin/company_assignments/bulk_update",
        params: { user_id: home_staff.id, company_ids: [] }
      expect(response).to have_http_status(:ok)

      get "/api/v1/admin/employees", headers: headers
      expect(response).to have_http_status(:forbidden), response.body
      get "/api/v1/admin/pay_periods", headers: headers
      expect(response).to have_http_status(:forbidden), response.body
    end
  end
end
