# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Api::V1::Client::TeamAccess", type: :request do
  let!(:organization) { create(:organization) }
  let!(:company) { create(:company, organization: organization, name: "Harbor Finch Bakery", demo: false) }
  let!(:other_company) { create(:company, organization: organization, name: "Coral Ridge Supply", demo: false) }
  let!(:practice_copy) do
    create(
      :company,
      organization: organization,
      name: "Harbor Finch Practice",
      payroll_environment: "migration_rehearsal",
      test_workspace_purpose: "sandbox",
      migration_source_company: company,
      migration_rehearsal_status: "ready",
      test_workspace_expires_at: 2.days.from_now
    )
  end

  let!(:org_admin) do
    create(:user, organization: organization, company: company, role: "org_admin", name: "Internal Admin")
  end
  let!(:accountant) do
    create(:user, organization: organization, company: company, role: "accountant", name: "Internal Accountant")
  end
  let!(:client_manager) do
    create(
      :user,
      :with_client_assignment,
      organization: organization,
      company: company,
      role: "client",
      client_access_level: "manager",
      invitation_status: "accepted",
      name: "Alex Morgan",
      email: "alex.morgan@example.test",
      last_login_at: Time.utc(2026, 12, 6, 22, 15, 0),
      clerk_id: "user_secret_clerk_1",
      last_session_id_digest: "secret_session_digest",
      invite_nonce_digest: "secret_nonce_digest"
    )
  end
  let!(:client_viewer) do
    create(
      :user,
      :with_client_assignment,
      organization: organization,
      company: company,
      role: "client",
      client_access_level: "viewer",
      invitation_status: "accepted",
      name: "Jordan Lee",
      email: "jordan.lee@example.test",
      last_login_at: Time.utc(2026, 12, 5, 18, 30, 0)
    )
  end
  let!(:invited_client) do
    create(
      :user,
      :with_client_assignment,
      organization: organization,
      company: company,
      role: "client",
      client_access_level: "viewer",
      invitation_status: "pending",
      name: "Casey Park",
      email: "casey.park@example.test",
      last_login_at: nil,
      clerk_invitation_id: "inv_secret_123"
    )
  end

  around do |example|
    original = ENV["E2E_TEST_MODE"]
    ENV["E2E_TEST_MODE"] = "true"
    example.run
  ensure
    original.nil? ? ENV.delete("E2E_TEST_MODE") : ENV["E2E_TEST_MODE"] = original
  end

  before do
    allow(ClientPortalThreadChannel).to receive(:broadcast_thread)
    CompanyAssignment.create!(user: accountant, company: company)
  end

  def auth_headers(user, target_company = company)
    { "X-E2E-User-Email" => user.email, "X-Company-Id" => target_company.id.to_s }
  end

  def enable_firm_ops!(target = company)
    ModuleSwitch.turn_on!(
      target,
      ModuleSwitch::FIRM_OPS_KEY,
      actor: org_admin,
      expected_id: nil,
      checks: {}
    )
  end

  describe "GET /api/v1/companies firm_ops_enabled flag" do
    it "exposes firm_ops_enabled only when payroll.firm_ops is ON and omits it when OFF or on practice copies" do
      CompanyAssignment.create!(user: client_manager, company: other_company)

      get "/api/v1/companies", headers: auth_headers(client_manager)
      expect(response).to have_http_status(:ok)
      by_id = response.parsed_body.fetch("companies").index_by { |row| row.fetch("id") }
      expect(by_id.fetch(company.id)).not_to have_key("firm_ops_enabled")
      expect(by_id.fetch(other_company.id)).not_to have_key("firm_ops_enabled")

      enable_firm_ops!(company)

      get "/api/v1/companies", headers: auth_headers(client_manager)
      expect(response).to have_http_status(:ok)
      by_id = response.parsed_body.fetch("companies").index_by { |row| row.fetch("id") }
      expect(by_id.fetch(company.id).fetch("firm_ops_enabled")).to be(true)
      expect(by_id.fetch(other_company.id)).not_to have_key("firm_ops_enabled")
    end
  end

  describe "switch-off and practice-copy refusal" do
    it "refuses GET and POST when payroll.firm_ops is OFF" do
      get "/api/v1/client/team_access", headers: auth_headers(client_manager)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.fetch("code")).to eq("module_switch_off")

      expect do
        post "/api/v1/client/team_access/change_requests",
          headers: auth_headers(client_manager),
          params: {
            request_type: "add_user",
            target_name: "Taylor Brooks",
            target_email: "taylor.brooks@example.test",
            requested_role: "viewer"
          }
      end.not_to change(ClientPortalThread, :count)

      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.fetch("code")).to eq("module_switch_off")
    end

    it "refuses practice-copy logins on both endpoints" do
      practice_login = create(
        :user,
        organization: organization,
        company: practice_copy,
        practice_company: practice_copy,
        role: "client",
        client_access_level: "manager",
        name: "Practice Manager",
        email: "practice.manager@example.invalid"
      )
      CompanyAssignment.create!(user: practice_login, company: practice_copy)

      get "/api/v1/client/team_access", headers: auth_headers(practice_login, practice_copy)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.fetch("code")).to eq("module_switch_off")

      expect do
        post "/api/v1/client/team_access/change_requests",
          headers: auth_headers(practice_login, practice_copy),
          params: {
            request_type: "add_user",
            target_name: "Taylor Brooks",
            target_email: "taylor.brooks@example.test",
            requested_role: "viewer"
          }
      end.not_to change(ClientPortalThread, :count)
      expect(response).to have_http_status(:forbidden)
    end
  end

  describe "role gating (manager-only)" do
    before { enable_firm_ops! }

    it "returns 403 Forbidden for view-only client users on BOTH endpoints without leaking directory data" do
      get "/api/v1/client/team_access", headers: auth_headers(client_viewer)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.fetch("code")).to eq("client_manager_required")
      expect(response.body).not_to include(client_manager.email, invited_client.email)

      expect do
        post "/api/v1/client/team_access/change_requests",
          headers: auth_headers(client_viewer),
          params: {
            request_type: "add_user",
            target_name: "Taylor Brooks",
            target_email: "taylor.brooks@example.test",
            requested_role: "viewer"
          }
      end.not_to change(ClientPortalThread, :count)
      expect(response).to have_http_status(:forbidden)
    end

    it "refuses Cornerstone staff users on both client Team Access endpoints" do
      [ org_admin, accountant ].each do |staff|
        get "/api/v1/client/team_access", headers: auth_headers(staff)
        expect(response).to have_http_status(:forbidden)
        expect(response.parsed_body.fetch("error")).to eq("Client portal access required")

        post "/api/v1/client/team_access/change_requests",
          headers: auth_headers(staff),
          params: {
            request_type: "add_user",
            target_name: "Taylor Brooks",
            target_email: "taylor.brooks@example.test",
            requested_role: "viewer"
          }
        expect(response).to have_http_status(:forbidden)
      end
    end
  end

  describe "GET /api/v1/client/team_access" do
    before { enable_firm_ops! }

    it "returns only eligible active and invited same-company non-practice client users with safe fields only" do
      # Staff, employees, inactive, expired, revoked, practice, and other-company users must all be excluded.
      staff_admin = create(:user, organization: organization, company: company, role: "admin", name: "Staff Admin")
      CompanyAssignment.create!(user: staff_admin, company: company)

      staff_manager = create(:user, organization: organization, company: company, role: "manager", name: "Staff Manager")
      CompanyAssignment.create!(user: staff_manager, company: company)

      employee_user = create(:user, organization: organization, company: company, role: "employee", name: "Employee Login")
      CompanyAssignment.create!(user: employee_user, company: company)

      portal_employee = create(:user, organization: organization, company: company, role: "portal_employee", name: "Portal Employee")
      CompanyAssignment.create!(user: portal_employee, company: company)

      inactive_client = create(
        :user,
        :with_client_assignment,
        organization: organization,
        company: company,
        role: "client",
        active: false,
        name: "Inactive Client",
        email: "inactive.client@example.test"
      )

      expired_client = create(
        :user,
        organization: organization,
        company: company,
        role: "client",
        active: true,
        name: "Expired Client",
        email: "expired.client@example.test"
      )
      CompanyAssignment.create!(user: expired_client, company: company, expires_at: 1.hour.ago)

      # Home company matches, but no assignment exists (revoked).
      revoked_client = create(
        :user,
        organization: organization,
        company: company,
        role: "client",
        active: true,
        name: "Revoked Client",
        email: "revoked.client@example.test"
      )

      other_company_client = create(
        :user,
        :with_client_assignment,
        organization: organization,
        company: other_company,
        role: "client",
        active: true,
        name: "Other Company Client",
        email: "other.client@example.test"
      )

      practice_login = create(
        :user,
        organization: organization,
        company: practice_copy,
        practice_company: practice_copy,
        role: "client",
        active: true,
        name: "Practice Login",
        email: "practice.login@example.invalid"
      )
      CompanyAssignment.create!(user: practice_login, company: practice_copy)

      # Give client_manager a second company assignment to confirm other-company metadata never leaks.
      CompanyAssignment.create!(user: client_manager, company: other_company)

      get "/api/v1/client/team_access", headers: auth_headers(client_manager)

      expect(response).to have_http_status(:ok)
      expect(response.headers.fetch("Cache-Control")).to eq("private, no-store")

      body = response.parsed_body
      expect(body.fetch("company")).to eq("id" => company.id, "name" => company.name)
      expect(body.fetch("counts")).to eq(
        "total" => 3,
        "managers" => 1,
        "viewers" => 2,
        "active" => 2,
        "invited" => 1
      )

      members = body.fetch("members")
      expect(members.map { |m| m.fetch("id") }).to eq([ client_manager.id, client_viewer.id, invited_client.id ])

      expected_keys = %w[
        id
        name
        email
        access_level
        access_level_label
        status
        status_label
        last_sign_in_at
        is_current_user
      ]
      members.each do |member|
        expect(member.keys).to match_array(expected_keys)
      end

      expect(members[0]).to include(
        "id" => client_manager.id,
        "name" => "Alex Morgan",
        "email" => "alex.morgan@example.test",
        "access_level" => "manager",
        "access_level_label" => "Manager",
        "status" => "active",
        "status_label" => "Active",
        "last_sign_in_at" => "2026-12-06T22:15:00Z",
        "is_current_user" => true
      )
      expect(members[1]).to include(
        "id" => client_viewer.id,
        "name" => "Jordan Lee",
        "access_level" => "viewer",
        "access_level_label" => "View-only",
        "status" => "active",
        "status_label" => "Active",
        "is_current_user" => false
      )
      expect(members[2]).to include(
        "id" => invited_client.id,
        "name" => "Casey Park",
        "access_level" => "viewer",
        "access_level_label" => "View-only",
        "status" => "invited",
        "status_label" => "Invited",
        "last_sign_in_at" => nil,
        "is_current_user" => false
      )

      excluded_markers = [
        org_admin.email,
        accountant.email,
        staff_admin.email,
        staff_manager.email,
        employee_user.email,
        portal_employee.email,
        inactive_client.email,
        expired_client.email,
        revoked_client.email,
        other_company_client.email,
        other_company.name,
        practice_login.email,
        "user_secret_clerk_1",
        "inv_secret_123",
        "secret_session_digest",
        "secret_nonce_digest",
        "clerk_id",
        "company_assignments"
      ]
      excluded_markers.each do |marker|
        expect(response.body).not_to include(marker)
      end
    end
  end

  describe "POST /api/v1/client/team_access/change_requests" do
    before { enable_firm_ops! }

    it "posts an add_user request to a portal thread visible in Client Inbox with audit log and zero user mutations" do
      expect do
        post "/api/v1/client/team_access/change_requests",
          headers: auth_headers(client_manager),
          params: {
            request_type: "add_user",
            target_name: "Taylor Brooks",
            target_email: "Taylor.Brooks@Example.Test",
            requested_role: "viewer",
            notes: "Needs read-only access for monthly payroll reports.",
            idempotency_key: "req-add-1"
          }
      end.to change(ClientPortalThread, :count).by(1)
        .and change(ClientPortalMessage, :count).by(1)
        .and change { AuditLog.where(action: "client_team_access#change_request", event_category: "security").count }.by(1)
        .and change { PortalNotificationEvent.where(event_type: "client_message", company_id: company.id).count }.by(1)
        .and change(User, :count).by(0)
        .and change(CompanyAssignment, :count).by(0)

      expect(response).to have_http_status(:created)
      body = response.parsed_body
      thread = ClientPortalThread.find(body.fetch("thread_id"))
      message = ClientPortalMessage.find(body.fetch("message_id"))

      expect(thread.company_id).to eq(company.id)
      expect(thread.created_by_id).to eq(client_manager.id)
      expect(thread.subject).to eq("Team access request: Add Taylor Brooks")
      expect(message.body).to include(
        "Request type: Add a team member",
        "Person: Taylor Brooks (taylor.brooks@example.test)",
        "Requested access: View-only",
        "Requested by: Alex Morgan (alex.morgan@example.test)",
        "Notes: Needs read-only access for monthly payroll reports."
      )
      expect(ClientPortalThreadChannel).to have_received(:broadcast_thread).with(thread, event: "thread_created")

      # Confirm visible in Cornerstone staff Client Inbox (admin portal threads endpoint).
      get "/api/v1/admin/portal_threads", headers: auth_headers(accountant)
      expect(response).to have_http_status(:ok)
      inbox_ids = response.parsed_body.fetch("data").map { |row| row.fetch("id") }
      expect(inbox_ids).to include(thread.id)

      # Replaying with the same idempotency_key returns 200 without duplicating the thread.
      expect do
        post "/api/v1/client/team_access/change_requests",
          headers: auth_headers(client_manager),
          params: {
            request_type: "add_user",
            target_name: "Taylor Brooks",
            target_email: "Taylor.Brooks@Example.Test",
            requested_role: "viewer",
            notes: "Needs read-only access for monthly payroll reports.",
            idempotency_key: "req-add-1"
          }
      end.not_to change(ClientPortalThread, :count)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("thread_id")).to eq(thread.id)

      # Reusing the same idempotency_key with a different payload returns 409 Conflict.
      post "/api/v1/client/team_access/change_requests",
        headers: auth_headers(client_manager),
        params: {
          request_type: "add_user",
          target_name: "Different Person",
          target_email: "different@example.test",
          requested_role: "manager",
          idempotency_key: "req-add-1"
        }
      expect(response).to have_http_status(:conflict)
    end

    it "replays accepted retries even after staff apply the requested role or the manager's name changes" do
      payload = {
        request_type: "change_role",
        target_user_id: client_viewer.id,
        requested_role: "manager",
        notes: "Promoted to backup payroll approver.",
        idempotency_key: "req-role-retry-1"
      }

      post "/api/v1/client/team_access/change_requests",
        headers: auth_headers(client_manager),
        params: payload
      expect(response).to have_http_status(:created)
      original = response.parsed_body

      # Staff processes the role change and the manager updates their display name before the client retries.
      client_viewer.update!(client_access_level: "manager")
      client_manager.update!(name: "Alex Morgan-Updated")

      expect do
        post "/api/v1/client/team_access/change_requests",
          headers: auth_headers(client_manager),
          params: payload
      end.not_to change(ClientPortalThread, :count)

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("thread_id")).to eq(original.fetch("thread_id"))
      expect(response.parsed_body.fetch("message_id")).to eq(original.fetch("message_id"))
      expect(response.parsed_body.fetch("request")).to eq(original.fetch("request"))

      # Changed inputs reusing the same retry key still return 409 Conflict.
      post "/api/v1/client/team_access/change_requests",
        headers: auth_headers(client_manager),
        params: payload.merge(notes: "Different notes")
      expect(response).to have_http_status(:conflict)
    end

    it "registers team_access in ActivityPresence::Areas so heartbeat normalization keeps the label" do
      expect(ActivityPresence::Areas.normalize("team_access", client: true)).to eq("team_access")
      expect(ActivityPresence::Areas.label_for("team_access", client: true)).to eq("Team Access")
    end

    it "posts change_role and remove_user requests for same-company users without modifying roles or assignments" do
      expect do
        post "/api/v1/client/team_access/change_requests",
          headers: auth_headers(client_manager),
          params: {
            request_type: "change_role",
            target_user_id: client_viewer.id,
            requested_role: "manager",
            notes: "Promoted to payroll backup approver."
          }
      end.to change(ClientPortalThread, :count).by(1)
        .and change(User, :count).by(0)
        .and change(CompanyAssignment, :count).by(0)

      expect(response).to have_http_status(:created)
      expect(client_viewer.reload.client_access_level).to eq("viewer")
      expect(response.parsed_body.dig("message", "body")).to include(
        "Request type: Change role",
        "Person: Jordan Lee (jordan.lee@example.test)",
        "Current access: View-only",
        "Requested access: Manager"
      )

      expect do
        post "/api/v1/client/team_access/change_requests",
          headers: auth_headers(client_manager),
          params: {
            request_type: "remove_user",
            target_user_id: invited_client.id,
            notes: "Left the company before accepting."
          }
      end.to change(ClientPortalThread, :count).by(1)
        .and change(User, :count).by(0)
        .and change(CompanyAssignment, :count).by(0)

      expect(response).to have_http_status(:created)
      expect(invited_client.reload.active).to be(true)
      expect(invited_client.company_assignments.where(company_id: company.id)).to exist
      expect(response.parsed_body.dig("message", "body")).to include(
        "Request type: Remove access",
        "Person: Casey Park (casey.park@example.test)",
        "Current access: View-only"
      )
    end

    it "rejects cross-company, staff, and invalid payloads with 422 and zero side effects" do
      other_company_client = create(
        :user,
        :with_client_assignment,
        organization: organization,
        company: other_company,
        role: "client",
        name: "Other Tenant User",
        email: "other.tenant@example.test"
      )

      invalid_payloads = [
        { request_type: "delete_everything", target_name: "Test", target_email: "a@example.test" },
        { request_type: "add_user", target_name: "", target_email: "bad-email", requested_role: "admin" },
        { request_type: "change_role", target_user_id: client_viewer.id, requested_role: "viewer" },
        { request_type: "remove_user", target_user_id: other_company_client.id },
        { request_type: "remove_user", target_user_id: accountant.id },
        { request_type: "remove_user" },
        { request_type: "add_user", target_name: "Valid Name", target_email: "valid@example.test", requested_role: "viewer", notes: "a" * 1001 }
      ]

      invalid_payloads.each do |payload|
        expect do
          post "/api/v1/client/team_access/change_requests",
            headers: auth_headers(client_manager),
            params: payload
        end.not_to change(ClientPortalThread, :count)

        expect(response).to have_http_status(:unprocessable_content), "Expected 422 for #{payload.inspect}, got #{response.status}: #{response.body}"
        expect(response.body).not_to include(other_company_client.email, accountant.email)
      end
    end
  end
end
