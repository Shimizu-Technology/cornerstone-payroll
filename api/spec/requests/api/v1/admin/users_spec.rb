require "rails_helper"

RSpec.describe "Api::V1::Admin::Users", type: :request do
  let!(:organization) { create(:organization, name: "Staff Firm") }
  let!(:company) { create(:company, organization: organization, name: "Staff HQ") }
  let!(:client_company) { create(:company, organization: organization, name: "Client A") }
  let!(:other_company) { create(:company, organization: organization, name: "Client B") }
  let!(:foreign_organization) { create(:organization, name: "Foreign Firm") }
  let!(:foreign_company) { create(:company, organization: foreign_organization, name: "Foreign Client") }
  let!(:admin_user) do
    User.create!(
      company: company,
      organization: organization,
      email: "users-admin@example.com",
      name: "Users Admin",
      role: "admin",
      active: true
    )
  end
  let!(:managed_user) do
    User.create!(
      company: company,
      organization: organization,
      email: "accountant@example.com",
      name: "Accountant User",
      role: "accountant",
      active: true
    )
  end
  let!(:assignment) { CompanyAssignment.create!(user: managed_user, company: client_company) }
  let!(:switched_company_user) do
    User.create!(
      company: other_company,
      organization: organization,
      email: "other-company-user@example.com",
      name: "Other Company User",
      role: "accountant",
      active: true
    )
  end
  let!(:manager_user) do
    User.create!(
      company: company,
      organization: organization,
      email: "manager@example.com",
      name: "Manager User",
      role: "manager",
      active: true
    )
  end
  let!(:super_admin_user) do
    User.create!(
      company: company,
      organization: organization,
      email: "users-super-admin@example.com",
      name: "Users Super Admin",
      role: "super_admin",
      active: true
    )
  end

  before do
    allow_any_instance_of(Api::V1::Admin::UsersController).to receive(:current_user).and_return(admin_user)
    allow_any_instance_of(Api::V1::Admin::UsersController).to receive(:current_user_id).and_return(admin_user.id)
    allow_any_instance_of(Api::V1::Admin::UsersController)
      .to receive(:create_clerk_invitation)
      .and_return({ success: false, error: "Clerk API not configured" })
  end

  describe "GET /api/v1/admin/users" do
    it "includes assigned company ids and company summaries for listed users" do
      get "/api/v1/admin/users"

      expect(response).to have_http_status(:ok)
      data = response.parsed_body.fetch("data")
      managed_payload = data.find { |row| row.fetch("id") == managed_user.id }

      expect(managed_payload).to include("assigned_company_ids" => [ client_company.id ])
      expect(managed_payload.fetch("assigned_companies")).to include(
        include(
          "id" => client_company.id,
          "name" => client_company.name
        )
      )
    end

    it "admins see all users regardless of selected company" do
      allow_any_instance_of(Api::V1::Admin::UsersController).to receive(:current_company_id).and_return(other_company.id)

      get "/api/v1/admin/users"

      expect(response).to have_http_status(:ok)
      data = response.parsed_body.fetch("data")
      expect(data.map { |row| row.fetch("id") }).to include(admin_user.id, managed_user.id, switched_company_user.id)
    end

    it "does not expose users from another organization" do
      foreign_user = User.create!(
        company: foreign_company,
        organization: foreign_organization,
        email: "foreign-user@example.com",
        name: "Foreign User",
        role: "admin",
        active: true
      )

      get "/api/v1/admin/users"

      expect(response).to have_http_status(:ok)
      data = response.parsed_body.fetch("data")
      expect(data.map { |row| row.fetch("id") }).not_to include(foreign_user.id)
    end
  end

  describe "authorization" do
    it "returns 403 for manager users because user management is admin-only" do
      allow_any_instance_of(Api::V1::Admin::UsersController).to receive(:current_user).and_return(manager_user)
      allow_any_instance_of(Api::V1::Admin::UsersController).to receive(:current_user_id).and_return(manager_user.id)

      get "/api/v1/admin/users"

      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.fetch("error")).to eq("Admin access required")
    end
  end

  describe "POST /api/v1/admin/users" do
    it "creates a user and saves client assignments in the same request" do
      expect {
        post "/api/v1/admin/users",
          params: {
            user: {
              email: "new-accountant@example.com",
              name: "New Accountant",
              role: "accountant",
              company_ids: [ client_company.id, other_company.id ]
            }
          }
      }.to change(User, :count).by(1)
        .and change(CompanyAssignment, :count).by(2)

      expect(response).to have_http_status(:created)
      payload = response.parsed_body.fetch("data")
      created_user = User.find(payload.fetch("id"))

      expect(created_user.company_assignments.order(:company_id).pluck(:company_id)).to eq([ client_company.id, other_company.id ])
      expect(payload.fetch("assigned_company_ids")).to match_array([ client_company.id, other_company.id ])
      expect(payload.fetch("assigned_companies")).to match_array([
        include("id" => client_company.id, "name" => client_company.name),
        include("id" => other_company.id, "name" => other_company.name)
      ])
      audit = AuditLog.find_by!(action: "users#created", record_id: created_user.id)
      expect(audit).to have_attributes(subject_name: "New Accountant", actor_name: admin_user.name, organization_id: organization.id)
      expect(audit.metadata.fetch("after_values")).to include("email" => "new-accountant@example.com", "role" => "accountant")
    end

    it "returns validation errors without persisting a user" do
      expect {
        post "/api/v1/admin/users",
          params: {
            user: {
              email: "",
              name: "Invalid User",
              role: "accountant",
              company_ids: [ client_company.id ]
            }
          }
      }.not_to change(User, :count)

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to include("Email can't be blank")
    end

    it "names a person in this firm who already has the email, and nobody elsewhere" do
      post "/api/v1/admin/users", params: { user: { email: managed_user.email, role: "accountant", company_ids: [ client_company.id ] } }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include("code" => "email_in_use",
        "existing_user" => { "id" => managed_user.id, "name" => managed_user.name, "email" => managed_user.email })

      foreign = User.create!(company: foreign_company, organization: foreign_organization, email: "foreign-person@example.com",
        name: "Foreign Person", role: "accountant", active: true)
      post "/api/v1/admin/users", params: { user: { email: foreign.email, role: "accountant", company_ids: [ client_company.id ] } }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include("code" => "email_unavailable")
      expect(response.parsed_body).not_to have_key("existing_user")
      expect(response.body).not_to include("Foreign Person")
    end

    it "keeps an invite without company_ids on the inviter's live client company" do
      expect {
        post "/api/v1/admin/users", params: { user: { email: "legacy-portal@example.com", role: "client" } }
      }.to change(User, :count).by(1)

      expect(response).to have_http_status(:created), response.body
      created = User.find_by!(email: "legacy-portal@example.com")
      expect(created.company_id).to eq(company.id)
      expect(created.accessible_company_ids).to eq([ company.id ])
    end

    it "refuses an invite without company_ids when the inviter's company can't be the client" do
      inactive = create(:company, organization: organization, name: "Closed Client", active: false)
      practice_copy = create(
        :company, organization: organization, name: "Client A practice", payroll_environment: "migration_rehearsal",
        test_workspace_purpose: "sandbox", migration_source_company_id: client_company.id, migration_rehearsal_status: "ready"
      )
      demo = create_demo_company(organization: organization)

      [ inactive, practice_copy, demo ].each do |home|
        admin_user.update_columns(company_id: home.id)
        admin_user.association(:company).reset

        expect {
          post "/api/v1/admin/users", params: { user: { email: "portal-user@example.com", role: "client" } }
        }.not_to change(User, :count)
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body.fetch("code")).to eq("client_required")
      end
    end

    it "requires at least one client when an explicit selection is empty" do
      [ { company_ids: [] }, { company_ids: [ "" ] } ].each do |assignment|
        expect {
          post "/api/v1/admin/users",
            params: { user: { email: "portal-user@example.com", role: "client", **assignment } }
        }.not_to change(User, :count)

        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body).to eq(
          "error" => "Choose at least one client for a client portal user.",
          "code" => "client_required"
        )
      end

      post "/api/v1/admin/users",
        params: { user: { email: "portal-user@example.com", role: "client", company_ids: [ client_company.id ] } }
      expect(response).to have_http_status(:created), response.body
      expect(User.find_by!(email: "portal-user@example.com").company_assignments.pluck(:company_id)).to eq([ client_company.id ])
    end

    it "invites a client user as a Client manager by default or a Client viewer, and lets staff change it later" do
      post "/api/v1/admin/users",
        params: { user: { email: "portal-manager@example.com", role: "client", company_ids: [ client_company.id ] } }
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body.dig("data", "client_access_level")).to eq("manager")

      post "/api/v1/admin/users", params: { user: { email: "portal-viewer@example.com", role: "client",
        client_access_level: "viewer", company_ids: [ client_company.id ] } }
      expect(response).to have_http_status(:created), response.body
      viewer = User.find_by!(email: "portal-viewer@example.com")
      expect(viewer).to be_client_viewer
      expect(AuditLog.where(action: "users#created", record_id: viewer.id).sole.metadata.dig("after_values", "client_access_level"))
        .to eq("viewer")

      get "/api/v1/admin/users"
      rows = response.parsed_body.fetch("data").index_by { |row| row.fetch("email") }
      expect(rows.fetch("portal-viewer@example.com")).to include("client_access_level" => "viewer")
      expect(rows.fetch("portal-manager@example.com")).to include("client_access_level" => "manager")
      expect(rows.fetch("accountant@example.com")["client_access_level"]).to be_nil

      patch "/api/v1/admin/users/#{viewer.id}", params: { user: { client_access_level: "manager" } }
      expect(response).to have_http_status(:ok), response.body
      expect(viewer.reload.client_access_level).to eq("manager")
      audit = AuditLog.where(action: "users#updated", record_id: viewer.id).order(:id).last
      expect(audit.metadata.fetch("changed_fields")).to eq([ "client_access_level" ])

      # A change from a stale form (it saw viewer; it's manager now) is refused.
      patch "/api/v1/admin/users/#{viewer.id}", params: { user: { client_access_level: "viewer", expected_client_access_level: "viewer" } }
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("client_access_changed")
      expect(viewer.reload.client_access_level).to eq("manager")
      # A name-only save leaves the level alone.
      patch "/api/v1/admin/users/#{viewer.id}", params: { user: { name: "Renamed Viewer" } }
      expect(response).to have_http_status(:ok)
      expect(viewer.reload).to have_attributes(name: "Renamed Viewer", client_access_level: "manager")

      patch "/api/v1/admin/users/#{viewer.id}", params: { user: { client_access_level: "owner" } }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(viewer.reload.client_access_level).to eq("manager")
    end

    it "prevents organization admins from creating platform super admins" do
      expect {
        post "/api/v1/admin/users",
          params: {
            user: {
              email: "platform-admin@example.com",
              name: "Platform Admin",
              role: "super_admin"
            }
          }
      }.not_to change(User, :count)

      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.fetch("error")).to eq("Cannot assign that role")
    end


    it "allows a super admin to create another super admin" do
      allow_any_instance_of(Api::V1::Admin::UsersController).to receive(:current_user).and_return(super_admin_user)
      allow_any_instance_of(Api::V1::Admin::UsersController).to receive(:current_user_id).and_return(super_admin_user.id)

      post "/api/v1/admin/users", params: {
        user: { email: "second-super-admin@example.com", name: "Second Super Admin", role: "super_admin" }
      }

      expect(response).to have_http_status(:created)
      expect(User.find(response.parsed_body.dig("data", "id"))).to be_super_admin
    end

    # Organization admins can reset other people's two-step sign-in.
    it "lets only a super admin create an organization admin" do
      org_admin = create(:user, organization: organization, company: company, role: "org_admin")
      [ admin_user, org_admin ].each do |actor|
        allow_any_instance_of(Api::V1::Admin::UsersController).to receive(:current_user).and_return(actor)
        allow_any_instance_of(Api::V1::Admin::UsersController).to receive(:current_user_id).and_return(actor.id)

        expect {
          post "/api/v1/admin/users", params: { user: { email: "new-org-admin@example.com", role: "org_admin" } }
        }.not_to change(User, :count)
        expect(response).to have_http_status(:forbidden), actor.role
        expect(response.parsed_body.fetch("error")).to eq("Cannot assign that role")
      end

      allow_any_instance_of(Api::V1::Admin::UsersController).to receive(:current_user).and_return(super_admin_user)
      allow_any_instance_of(Api::V1::Admin::UsersController).to receive(:current_user_id).and_return(super_admin_user.id)
      post "/api/v1/admin/users", params: { user: { email: "new-org-admin@example.com", role: "org_admin" } }

      expect(response).to have_http_status(:created)
      expect(User.find(response.parsed_body.dig("data", "id"))).to be_org_admin
    end
  end

  describe "PATCH /api/v1/admin/users/:id" do
    %w[employee portal_employee].each do |role|
      it "allows a name-only edit for an existing #{role}" do
        legacy_user = create(:user, organization: organization, company: company, role: role)

        patch "/api/v1/admin/users/#{legacy_user.id}", params: { user: { name: "Updated Name" } }

        expect(response).to have_http_status(:ok)
        expect(legacy_user.reload).to have_attributes(name: "Updated Name", role: role)
      end
    end

    it "keeps super admin rows outside an organization admin's update scope" do
      patch "/api/v1/admin/users/#{super_admin_user.id}", params: { user: { name: "Updated Name" } }

      expect(response).to have_http_status(:not_found)
      expect(super_admin_user.reload.name).to eq("Users Super Admin")
    end

    it "updates role and client assignments together" do
      patch "/api/v1/admin/users/#{managed_user.id}",
        params: {
          user: {
            name: "Updated Accountant",
            role: "manager",
            company_ids: [ other_company.id ]
          }
        }

      expect(response).to have_http_status(:ok)
      managed_user.reload
      expect(managed_user.name).to eq("Updated Accountant")
      expect(managed_user.role).to eq("manager")
      expect(managed_user.company_assignments.pluck(:company_id)).to eq([ other_company.id ])

      payload = response.parsed_body.fetch("data")
      expect(payload.fetch("assigned_company_ids")).to eq([ other_company.id ])
      expect(payload.fetch("assigned_companies")).to eq([
        {
          "id" => other_company.id,
          "name" => other_company.name,
          "test_workspace" => false,
          "workspace_access_level" => nil
        }
      ])
      audit = AuditLog.find_by!(action: "users#updated", record_id: managed_user.id)
      expect(audit.metadata.fetch("changed_fields")).to include("name", "role", "assigned_company_ids")
    end

    it "lets only a super admin grant or remove organization admin" do
      org_admin = create(:user, organization: organization, company: company, role: "org_admin")
      [ admin_user, org_admin ].each do |actor|
        allow_any_instance_of(Api::V1::Admin::UsersController).to receive(:current_user).and_return(actor)
        allow_any_instance_of(Api::V1::Admin::UsersController).to receive(:current_user_id).and_return(actor.id)

        patch "/api/v1/admin/users/#{managed_user.id}", params: { user: { role: "org_admin" } }
        expect(response).to have_http_status(:forbidden), "#{actor.role} granting"
        expect(managed_user.reload.role).to eq("accountant")
      end

      allow_any_instance_of(Api::V1::Admin::UsersController).to receive(:current_user).and_return(admin_user)
      allow_any_instance_of(Api::V1::Admin::UsersController).to receive(:current_user_id).and_return(admin_user.id)
      patch "/api/v1/admin/users/#{org_admin.id}", params: { user: { role: "admin" } }
      expect(response).to have_http_status(:forbidden)
      expect(org_admin.reload.role).to eq("org_admin")

      # A name edit that resends the unchanged role is not a grant.
      patch "/api/v1/admin/users/#{org_admin.id}", params: { user: { name: "Renamed Org Admin", role: "org_admin" } }
      expect(response).to have_http_status(:ok)
      expect(org_admin.reload.name).to eq("Renamed Org Admin")

      allow_any_instance_of(Api::V1::Admin::UsersController).to receive(:current_user).and_return(super_admin_user)
      allow_any_instance_of(Api::V1::Admin::UsersController).to receive(:current_user_id).and_return(super_admin_user.id)
      patch "/api/v1/admin/users/#{managed_user.id}", params: { user: { role: "org_admin" } }
      expect(response).to have_http_status(:ok)
      expect(managed_user.reload.role).to eq("org_admin")
      patch "/api/v1/admin/users/#{org_admin.id}", params: { user: { role: "admin" } }
      expect(response).to have_http_status(:ok)
      expect(org_admin.reload.role).to eq("admin")
    end

    it "clears stale client assignments when the role no longer uses them" do
      patch "/api/v1/admin/users/#{managed_user.id}",
        params: {
          user: {
            role: "admin"
          }
        }

      expect(response).to have_http_status(:ok)
      managed_user.reload
      expect(managed_user.role).to eq("admin")
      expect(managed_user.company_assignments).to be_empty

      payload = response.parsed_body.fetch("data")
      expect(payload).not_to have_key("assigned_company_ids")
      expect(payload).not_to have_key("assigned_companies")
    end

    it "allows non-assignment edits for users in another staff workspace without mutating existing assignments" do
      CompanyAssignment.create!(user: switched_company_user, company: client_company)

      patch "/api/v1/admin/users/#{switched_company_user.id}",
        params: {
          user: {
            name: "Renamed Other Company User",
            role: "accountant"
          }
        }

      expect(response).to have_http_status(:ok)
      switched_company_user.reload
      expect(switched_company_user.name).to eq("Renamed Other Company User")
      expect(switched_company_user.role).to eq("accountant")
      expect(switched_company_user.company_assignments.pluck(:company_id)).to eq([ client_company.id ])
    end

    it "allows assignment changes for users in another staff workspace" do
      patch "/api/v1/admin/users/#{switched_company_user.id}",
        params: {
          user: {
            name: "Renamed Other Company User",
            role: "accountant",
            company_ids: [ client_company.id ]
          }
        }

      expect(response).to have_http_status(:ok)
      switched_company_user.reload
      expect(switched_company_user.name).to eq("Renamed Other Company User")
      expect(switched_company_user.company_assignments.pluck(:company_id)).to eq([ client_company.id ])
    end

    it "allows role changes for users in another staff workspace when the change would clear assignments" do
      CompanyAssignment.create!(user: switched_company_user, company: client_company)

      patch "/api/v1/admin/users/#{switched_company_user.id}",
        params: {
          user: {
            name: "Renamed Other Company User",
            role: "admin"
          }
        }

      expect(response).to have_http_status(:ok)
      switched_company_user.reload
      expect(switched_company_user.name).to eq("Renamed Other Company User")
      expect(switched_company_user.role).to eq("admin")
      expect(switched_company_user.company_assignments).to be_empty
    end

    it "does not let a colocated super admin satisfy the last organization admin guard" do
      super_admin = User.create!(
        company: company,
        organization: organization,
        email: "platform-peer@example.com",
        name: "Platform Peer",
        role: "super_admin",
        active: true
      )
      expect(super_admin).to be_present
      allow_any_instance_of(Api::V1::Admin::UsersController).to receive(:current_user).and_return(super_admin)
      allow_any_instance_of(Api::V1::Admin::UsersController).to receive(:current_user_id).and_return(super_admin.id)

      patch "/api/v1/admin/users/#{admin_user.id}",
        params: {
          user: {
            role: "manager"
          }
        }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to eq("Cannot demote the last active admin")
      expect(admin_user.reload.role).to eq("admin")
    end

    it "rejects assignment changes outside the admin's accessible companies" do
      patch "/api/v1/admin/users/#{managed_user.id}",
        params: {
          user: {
            role: "accountant",
            company_ids: [ foreign_company.id ]
          }
        }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to include("One or more companies are not accessible")
      expect(managed_user.reload.company_assignments.pluck(:company_id)).to eq([ client_company.id ])
    end

    it "prevents super admins from saving cross-organization client assignments" do
      allow_any_instance_of(Api::V1::Admin::UsersController).to receive(:current_user).and_return(super_admin_user)
      allow_any_instance_of(Api::V1::Admin::UsersController).to receive(:current_user_id).and_return(super_admin_user.id)

      patch "/api/v1/admin/users/#{managed_user.id}",
        params: {
          user: {
            role: "accountant",
            company_ids: [ foreign_company.id ]
          }
        }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to include("Company must belong to the user's organization")
      expect(managed_user.reload.company_assignments.pluck(:company_id)).to eq([ client_company.id ])
    end
  end

  describe "DELETE /api/v1/admin/users/:id" do
    it "deletes the user while preserving historical records that reference them" do
      document = create(:client_document, company: client_company, uploaded_by: managed_user)
      change_request = EmployeeChangeRequest.create!(
        company: client_company,
        employee: create(:employee, company: client_company),
        requested_by: managed_user,
        proposed_changes: { "phone" => "671-555-0101" },
        original_values: {},
        direct_changes_applied: {}
      )

      expect {
        delete "/api/v1/admin/users/#{managed_user.id}", params: { user: {} }
      }.to change(User, :count).by(-1)

      expect(response).to have_http_status(:no_content)
      expect(document.reload.uploaded_by_id).to be_nil
      expect(change_request.reload.requested_by_id).to be_nil
    end

    it "keeps a user who recorded a W-4 election, since election history can't be rewritten" do
      employee = create(:employee, company: client_company)
      election = employee.employee_w4_elections.create!(company: client_company, effective_on: Date.new(2026, 1, 5), filing_status: "single",
        w4_form_version: 2026, w4_signed_on: Date.new(2026, 1, 5), source: "staff", reason: "Synthetic W-4", created_by: managed_user)

      expect { delete "/api/v1/admin/users/#{managed_user.id}" }.not_to change(User, :count)

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include("code" => "user_has_retained_history")
      expect(election.reload.created_by_id).to eq(managed_user.id)
    end

    it "keeps a user who has recorded audit logs, since audit history is append-only" do
      audit = AuditLog.record!(user: managed_user, company_id: client_company.id,
        organization_id: organization.id, action: "employees#update", record_type: "employees")

      expect { delete "/api/v1/admin/users/#{managed_user.id}" }.not_to change(User, :count)

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include("code" => "user_has_retained_history")
      expect(audit.reload.user_id).to eq(managed_user.id)
    end
  end

  describe "primary platform owner protection" do
    let!(:platform_owner) do
      User.create!(
        company: company,
        organization: organization,
        email: User::PRIMARY_PLATFORM_OWNER_EMAIL,
        name: "Leon",
        role: "super_admin",
        active: true,
        platform_owner: true
      )
    end

    before do
      allow_any_instance_of(Api::V1::Admin::UsersController).to receive(:current_user).and_return(super_admin_user)
      allow_any_instance_of(Api::V1::Admin::UsersController).to receive(:current_user_id).and_return(super_admin_user.id)
    end

    it "identifies the owner and refuses role, status, or deletion mutations" do
      get "/api/v1/admin/users/#{platform_owner.id}"
      expect(response.parsed_body.dig("data", "platform_owner")).to be(true)

      patch "/api/v1/admin/users/#{platform_owner.id}", params: { user: { role: "admin" } }
      expect(response).to have_http_status(:unprocessable_entity)

      post "/api/v1/admin/users/#{platform_owner.id}/deactivate"
      expect(response).to have_http_status(:unprocessable_entity)

      expect {
        delete "/api/v1/admin/users/#{platform_owner.id}"
      }.not_to change(User, :count)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(platform_owner.reload).to be_super_admin
      expect(platform_owner).to be_active
    end
  end

  describe "POST /api/v1/admin/users/:id/resend_invitation" do
    before do
      managed_user.update!(
        invitation_status: "pending",
        clerk_invitation_id: nil,
        invited_at: 2.days.ago
      )
    end

    it "confirms a queued resend even when the exact audit insert fails" do
      allow_any_instance_of(Api::V1::Admin::UsersController)
        .to receive(:create_clerk_invitation)
        .and_return({ success: true, url: "https://accounts.example.test/invitations/new", invitation_id: "inv_new" })
      expect_any_instance_of(Api::V1::Admin::UsersController)
        .to receive(:send_invite_email)
        .with(managed_user, "https://accounts.example.test/invitations/new", "inv_new")
        .once
        .and_return("queued")
      allow_any_instance_of(Api::V1::Admin::UsersController)
        .to receive(:record_user_audit!)
        .and_raise(ActiveRecord::ConnectionNotEstablished, "audit database unavailable")

      previous_invited_at = managed_user.invited_at
      post "/api/v1/admin/users/#{managed_user.id}/resend_invitation"

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include(
        "invitation_delivery_status" => "queued",
        "invitation_sent" => false,
        "invitation_error" => nil
      )
      expect(managed_user.reload.invited_at).to be > previous_invited_at
      expect(AuditLog.find_by!(record_id: managed_user.id)).to have_attributes(
        action: "users#invitation_resent",
        event_category: "security"
      )
    end

    it "leaves a pending employee app sign-up to its employee link" do
      managed_user.update_columns(role: User.roles.fetch("portal_employee"))
      expect_any_instance_of(Api::V1::Admin::UsersController).not_to receive(:create_clerk_invitation)

      post "/api/v1/admin/users/#{managed_user.id}/resend_invitation"

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("employee's record")
    end

    it "refuses a turned-off login that never accepted its invite" do
      managed_user.update_columns(active: false)
      expect_any_instance_of(Api::V1::Admin::UsersController).not_to receive(:create_clerk_invitation)

      post "/api/v1/admin/users/#{managed_user.id}/resend_invitation"

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq("This login is turned off. Turn it on before resending the invite.")
    end
  end

  # Organization admins can reset other people's two-step sign-in, so every
  # invitation or role write involving org_admin or super_admin needs a
  # super admin (StaffRolePolicy.privileged_role_write_allowed?).
  describe "privileged invitations and roles" do
    let!(:pending_org_admin) do
      User.create!(company: company, organization: organization, email: "invited-org-admin@example.com",
        name: "Invited Org Admin", role: "org_admin", active: true, invitation_status: "pending",
        clerk_id: "pending_#{SecureRandom.uuid}", clerk_invitation_id: nil)
    end
    let(:clerk) { instance_double(ClerkInvitationService, configured?: true) }

    def act_as(actor)
      allow_any_instance_of(Api::V1::Admin::UsersController).to receive(:current_user).and_return(actor)
      allow_any_instance_of(Api::V1::Admin::UsersController).to receive(:current_user_id).and_return(actor.id)
    end

    before do
      allow(ClerkInvitationService).to receive(:new).and_return(clerk)
      allow_any_instance_of(Api::V1::Admin::UsersController).to receive(:create_clerk_invitation).and_call_original
      allow_any_instance_of(Api::V1::Admin::UsersController).to receive(:send_invite_email).and_return("queued")
    end

    it "refuses a plain admin or organization admin re-addressing a pending organization admin's invitation" do
      org_admin = create(:user, organization: organization, company: company, role: "org_admin")
      [ admin_user, org_admin ].each do |actor|
        act_as(actor)
        patch "/api/v1/admin/users/#{pending_org_admin.id}", params: { user: { email: "attacker@example.com" } }

        expect(response).to have_http_status(:forbidden), actor.role
        expect(response.parsed_body).to include("code" => "privileged_role")
        expect(pending_org_admin.reload.email).to eq("invited-org-admin@example.com")
      end

      act_as(super_admin_user)
      patch "/api/v1/admin/users/#{pending_org_admin.id}", params: { user: { email: "new-address@example.com" } }
      expect(response).to have_http_status(:ok)
      expect(pending_org_admin.reload.email).to eq("new-address@example.com")
    end

    it "refuses a plain admin or organization admin resending a privileged invitation, without calling Clerk" do
      org_admin = create(:user, organization: organization, company: company, role: "org_admin")
      allow(clerk).to receive(:create_invitation)
      [ admin_user, org_admin ].each do |actor|
        act_as(actor)
        post "/api/v1/admin/users/#{pending_org_admin.id}/resend_invitation"

        expect(response).to have_http_status(:forbidden), actor.role
        expect(response.parsed_body).to include("code" => "privileged_role")
      end
      expect(clerk).not_to have_received(:create_invitation)

      act_as(super_admin_user)
      allow(clerk).to receive(:create_invitation)
        .and_return(success: true, url: "https://accounts.example.test/invitations/new", invitation_id: "inv_new")
      post "/api/v1/admin/users/#{pending_org_admin.id}/resend_invitation"
      expect(response).to have_http_status(:ok)
      expect(clerk).to have_received(:create_invitation)
        .with(hash_including(public_metadata: hash_including(role: "org_admin"))).once
    end

    it "refuses an invitation for a privileged role at the invitation boundary unless a super admin sends it" do
      allow(clerk).to receive(:create_invitation)
      invitation = PayrollInvitation.new(clerk: clerk)

      [ nil, admin_user ].each do |actor|
        result = invitation.send_invite(pending_org_admin, redirect_url: "https://app.example.test/login", actor: actor)
        expect(result).to include(success: false, forbidden: :privileged_role, previous_invitation: :kept)
      end
      expect(clerk).not_to have_received(:create_invitation)
    end

    it "decides a role change on the locked, freshly read row, so a concurrent promotion isn't overwritten" do
      # A super admin promotes the person after this request loaded them,
      # but before it locks the row.
      allow_any_instance_of(Api::V1::Admin::UsersController).to receive(:user_params).and_wrap_original do |original|
        User.where(id: managed_user.id).update_all(role: User.roles.fetch("org_admin"))
        original.call
      end

      # Allowed for the accountant the admin loaded; a demotion of the
      # organization admin the row now holds.
      patch "/api/v1/admin/users/#{managed_user.id}", params: { user: { name: "Renamed", role: "manager" } }

      expect(response).to have_http_status(:forbidden)
      expect(managed_user.reload).to have_attributes(role: "org_admin", name: "Accountant User")
    end

    it "refuses a resend when the person became privileged after the controller's check" do
      managed_user.update!(invitation_status: "pending", clerk_id: "pending_#{SecureRandom.uuid}", clerk_invitation_id: nil)
      allow(clerk).to receive(:create_invitation)
      allow_any_instance_of(PayrollInvitation).to receive(:send_invite).and_wrap_original do |original, user, **options|
        User.where(id: managed_user.id).update_all(role: User.roles.fetch("org_admin"))
        original.call(user, **options)
      end

      post "/api/v1/admin/users/#{managed_user.id}/resend_invitation"

      expect(clerk).not_to have_received(:create_invitation)
      expect(response.parsed_body).to include("invitation_delivery_status" => "failed",
        "invitation_error" => PayrollInvitation::PRIVILEGED_INVITATION_MESSAGE)
      expect(managed_user.reload.role).to eq("org_admin")
    end
  end
end
