# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Tax staff first-time invitation and role changes (#868)", type: :request do
  let(:organization) { create(:organization, name: "Cornerstone Tax Org", tax_staff_shared_login_enabled: true) }
  let(:other_org) { create(:organization, name: "Other Firm Org", tax_staff_shared_login_enabled: true) }
  let(:company) { create(:company, organization: organization, name: "Cornerstone HQ") }
  let(:client_company) { create(:company, organization: organization, name: "Client Co") }
  let(:other_company) { create(:company, organization: other_org, name: "Other HQ") }

  let(:org_admin) { create(:user, organization: organization, company: company, role: :org_admin, clerk_id: "user_org_admin_868") }
  let(:super_admin) { create(:user, organization: organization, company: company, role: :super_admin, clerk_id: "user_super_admin_868") }
  let(:manager) { create(:user, organization: organization, company: company, role: :manager, clerk_id: "user_manager_868") }
  let(:accountant) { create(:user, organization: organization, company: company, role: :accountant, clerk_id: "user_acct_868") }
  let(:client_user) { create(:user, organization: organization, company: company, role: :client, clerk_id: "user_client_868") }
  let(:portal_employee) { create(:user, organization: organization, company: company, role: :portal_employee, clerk_id: "user_portal_emp_868") }

  let(:actor) { org_admin }
  let(:clerk_provider) { instance_double(ClerkInvitationService, configured?: true) }

  let(:rsa_key) { OpenSSL::PKey::RSA.generate(2048) }
  let(:kid) { "tax-staff-868-kid" }
  let(:jwk_hash) { JWT::JWK.new(rsa_key, kid).export.stringify_keys }
  let(:payroll_issuer) { "https://clerk.payroll.example.test" }
  let(:payroll_origin) { "https://payroll.example.test" }
  let(:tax_origin) { "https://tax.example.test" }
  let(:shared_secret) { "s" * 40 }

  def mint_jwt(sub:, azp:, iss: payroll_issuer, fva: [ 0, 0 ], two_factor_enabled: true, sid: "sess_868_1", exp: 5.minutes.from_now.to_i)
    payload = {
      "sub" => sub,
      "iss" => iss,
      "azp" => azp,
      "sid" => sid,
      "iat" => Time.current.to_i,
      "nbf" => 1.minute.ago.to_i,
      "exp" => exp,
      "fva" => fva,
      "two_factor_enabled" => two_factor_enabled
    }
    JWT.encode(payload, rsa_key, "RS256", { kid: kid })
  end

  def post_tax_verify(token:, origin: tax_origin)
    post "/api/v1/internal/tax_staff_access/verify",
      params: { token: token, origin: origin }.to_json,
      headers: {
        "CONTENT_TYPE" => "application/json",
        "X-Shared-Secret" => shared_secret
      }
  end

  around do |example|
    saved = ENV.to_h.slice(
      "TAX_STAFF_AUTH_SHARED_SECRET",
      "TAX_STAFF_ALLOWED_ORIGINS",
      "TAX_STAFF_ENTRANCE_URL",
      "CLERK_ISSUER",
      "CLERK_AUTHORIZED_PARTIES",
      "REQUIRE_MFA",
      "RESEND_API_KEY",
      "RESEND_FROM_EMAIL"
    )
    ENV["TAX_STAFF_AUTH_SHARED_SECRET"] = shared_secret
    ENV["TAX_STAFF_ALLOWED_ORIGINS"] = tax_origin
    ENV["TAX_STAFF_ENTRANCE_URL"] = "#{tax_origin}/staff/sign-in"
    ENV["CLERK_ISSUER"] = payroll_issuer
    ENV["CLERK_AUTHORIZED_PARTIES"] = payroll_origin
    ENV["REQUIRE_MFA"] = "false"
    ENV["RESEND_API_KEY"] = "re_test_868"
    ENV["RESEND_FROM_EMAIL"] = "payroll@mail.example"
    example.run
  ensure
    saved.each_key { |key| ENV[key] = saved[key] }
    (%w[
      TAX_STAFF_AUTH_SHARED_SECRET TAX_STAFF_ALLOWED_ORIGINS TAX_STAFF_ENTRANCE_URL
      CLERK_ISSUER CLERK_AUTHORIZED_PARTIES REQUIRE_MFA RESEND_API_KEY RESEND_FROM_EMAIL
    ] - saved.keys).each { |key| ENV.delete(key) }
  end

  include TaxStaffStepUpHelpers

  before do
    allow_any_instance_of(ApplicationController).to receive(:auth_disabled?).and_return(true)
    allow_any_instance_of(ApplicationController).to receive(:current_user).and_return(actor)
    supply_fresh_second_factor!
    allow(ClerkInvitationService).to receive(:new).and_return(clerk_provider)
    allow(StagingOutboundPolicy).to receive(:staging?).and_return(false)
    allow(clerk_provider).to receive(:create_invitation).and_return(
      success: true,
      invitation_id: "inv_tax_868",
      url: "https://clerk.payroll.example.test/v1/tickets/accept?ticket=tk_tax_868"
    )
  end

  describe "POST /api/v1/admin/tax_staff_access_grants/invite" do
    it "atomically creates a tax_only user and active TaxStaffAccessGrant, sends Clerk invite, and writes security AuditLogs" do
      captured_metadata = nil
      expect(clerk_provider).to receive(:create_invitation) do |email:, redirect_url:, public_metadata:, ignore_existing:|
        expect(email).to eq("new-tax-staff@example.test")
        expect(redirect_url).to end_with("/login/invite/#{public_metadata.fetch(:payroll_user_id)}")
        expect(ignore_existing).to be(false)
        expect(public_metadata[:role]).to eq("tax_only")
        expect(public_metadata[:organization_id]).to eq(organization.id)
        expect(public_metadata[:payroll_invite_nonce]).to match(/\A[0-9a-f]{64}\z/)
        captured_metadata = public_metadata
        {
          success: true,
          invitation_id: "inv_tax_atomic_1",
          url: "https://clerk.payroll.example.test/v1/tickets/accept?ticket=tk_tax_atomic_1"
        }
      end

      expect do
        post "/api/v1/admin/tax_staff_access_grants/invite", params: {
          email: "new-tax-staff@example.test",
          name: "Taylor Tax",
          tax_role: "admin",
          tax_user_id: 4101,
          metadata: { source: "tax_admin_invite" }
        }
      end.to change(User, :count).by(1)
        .and change(TaxStaffAccessGrant, :count).by(1)
        .and have_enqueued_job(SendUserInviteEmailJob)

      expect(response).to have_http_status(:created)
      body = response.parsed_body
      expect(body.dig("data", "tax_role")).to eq("admin")
      expect(body.dig("data", "tax_user_id")).to eq(4101)
      expect(body.dig("data", "status")).to eq("active")
      expect(body.dig("user", "role")).to eq("tax_only")
      expect(body.dig("user", "invitation_status")).to eq("pending")
      expect(body["invitation_delivery_status"]).to eq("queued")

      created_user = User.find(body.dig("user", "id"))
      created_grant = TaxStaffAccessGrant.find(body.dig("data", "id"))

      expect(created_user.clerk_id).to start_with("pending_")
      expect(created_user.clerk_invitation_id).to eq("inv_tax_atomic_1")
      expect(created_user.invite_nonce_digest).to eq(Digest::SHA256.hexdigest(captured_metadata[:payroll_invite_nonce]))
      expect(created_user.accessible_company_ids).to eq([])
      expect(created_user.company_assignments).to be_empty
      expect(MfaPolicy.required_for?(user: created_user)).to be(true)

      user_audit = AuditLog.find_by!(action: "users#created", record_id: created_user.id)
      expect(user_audit.event_category).to eq("security")
      expect(user_audit.metadata).to include(
        "tax_staff_access_grant_id" => created_grant.id,
        "tax_role" => "admin",
        "tax_user_id" => 4101
      )
      expect(AuditLog.where(action: "tax_staff_access_grants#granted", record_id: created_grant.id, event_category: "security")).to exist
    end

    it "rolls back atomically without leaving an orphan user on missing/invalid tax_role, missing/invalid tax_user_id, duplicate tax_user_id, or duplicate email" do
      expect(clerk_provider).not_to receive(:create_invitation)

      # Missing tax_role
      expect do
        post "/api/v1/admin/tax_staff_access_grants/invite", params: {
          email: "missing-role@example.test",
          name: "Missing Role",
          tax_user_id: 9001
        }
      end.to change(User, :count).by(0).and change(TaxStaffAccessGrant, :count).by(0)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["code"]).to eq("tax_role_required")

      # Invalid tax_role
      expect do
        post "/api/v1/admin/tax_staff_access_grants/invite", params: {
          email: "bad-role@example.test",
          name: "Bad Role",
          tax_role: "client",
          tax_user_id: 9002
        }
      end.to change(User, :count).by(0).and change(TaxStaffAccessGrant, :count).by(0)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["code"]).to eq("invalid_tax_role")

      # Missing / blank / non-positive / non-numeric tax_user_id
      [ nil, "", "   ", 0, -5, "abc" ].each_with_index do |invalid_tax_user_id, idx|
        params = {
          email: "bad-tax-id-#{idx}@example.test",
          name: "Bad Tax Id",
          tax_role: "employee"
        }
        params[:tax_user_id] = invalid_tax_user_id unless invalid_tax_user_id.nil?

        expect do
          post "/api/v1/admin/tax_staff_access_grants/invite", params: params
        end.to change(User, :count).by(0).and change(TaxStaffAccessGrant, :count).by(0)
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body["code"]).to eq("tax_user_id_required")
        expect(response.parsed_body["error"]).to eq("Tax User ID is required when inviting a Tax-only staff member.")
      end

      # Duplicate tax_user_id collision
      existing_tax_user = create(:user, organization: organization, company: company, role: :tax_only)
      TaxStaffAccessGrant.create!(
        organization: organization,
        user: existing_tax_user,
        tax_role: "employee",
        tax_user_id: 9009,
        status: "active",
        granted_by: org_admin,
        granted_at: Time.current
      )

      expect do
        post "/api/v1/admin/tax_staff_access_grants/invite", params: {
          email: "collision-tax-id@example.test",
          name: "Collision User",
          tax_role: "employee",
          tax_user_id: 9009
        }
      end.to change(User, :count).by(0).and change(TaxStaffAccessGrant, :count).by(0)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("tax_user_already_bound")

      # Existing email refuses without hijacking or modifying existing user
      existing_client_email = client_user.email
      expect do
        post "/api/v1/admin/tax_staff_access_grants/invite", params: {
          email: existing_client_email,
          name: "Hijack Attempt",
          tax_role: "admin",
          tax_user_id: 9010
        }
      end.to change(User, :count).by(0).and change(TaxStaffAccessGrant, :count).by(0)
      expect(response).to have_http_status(:unprocessable_content)
      expect(client_user.reload.role).to eq("client")
    end

    it "enforces role authorization, org-scoping, view-as, and WriteMaintenance guards" do
      [ manager, accountant, client_user, portal_employee ].each do |denied_user|
        allow_any_instance_of(ApplicationController).to receive(:current_user).and_return(denied_user)
        post "/api/v1/admin/tax_staff_access_grants/invite", params: {
          email: "denied-#{denied_user.role}@example.test",
          tax_role: "employee"
        }
        expect(response).to have_http_status(:forbidden), "expected 403 for #{denied_user.role}"
      end

      # Cross-org org_admin refused
      allow_any_instance_of(ApplicationController).to receive(:current_user).and_return(org_admin)
      post "/api/v1/admin/tax_staff_access_grants/invite", params: {
        organization_id: other_org.id,
        email: "cross-org@example.test",
        tax_role: "employee"
      }
      expect(response).to have_http_status(:forbidden)

      # Super admin can invite into another organization
      other_company # ensure target org has a live company
      allow_any_instance_of(ApplicationController).to receive(:current_user).and_return(super_admin)
      post "/api/v1/admin/tax_staff_access_grants/invite", params: {
        organization_id: other_org.id,
        email: "super-invited@example.test",
        tax_role: "employee",
        tax_user_id: 9102
      }
      expect(response).to have_http_status(:created)
      expect(response.parsed_body.dig("data", "organization_id")).to eq(other_org.id)

      # View-as forbidden
      allow_any_instance_of(ApplicationController).to receive(:current_user).and_return(org_admin)
      grant = instance_double(ViewAsGrant, company_id: company.id)
      allow(Current).to receive(:view_as_grant).and_return(grant)
      post "/api/v1/admin/tax_staff_access_grants/invite", params: {
        email: "viewas@example.test",
        tax_role: "employee"
      }
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("view_as_forbidden")
      allow(Current).to receive(:view_as_grant).and_return(nil)

      # WriteMaintenance refused
      allow(WriteMaintenance).to receive(:enabled?).and_return(true)
      post "/api/v1/admin/tax_staff_access_grants/invite", params: {
        email: "maint@example.test",
        tax_role: "employee"
      }
      expect(response).to have_http_status(:service_unavailable)
    end
  end

  describe "POST /api/v1/admin/users with role: tax_only" do
    it "refuses tax_only creation without a valid tax_role, without a positive tax_user_id, or with Payroll company_ids" do
      expect(clerk_provider).not_to receive(:create_invitation)

      expect do
        post "/api/v1/admin/users", params: {
          user: { email: "no-tax-role@example.test", name: "No Tax Role", role: "tax_only", tax_user_id: 5201 }
        }
      end.to change(User, :count).by(0).and change(TaxStaffAccessGrant, :count).by(0)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["code"]).to eq("tax_role_required")

      expect do
        post "/api/v1/admin/users", params: {
          user: { email: "no-tax-user-id@example.test", name: "No Tax User ID", role: "tax_only", tax_role: "employee" }
        }
      end.to change(User, :count).by(0).and change(TaxStaffAccessGrant, :count).by(0)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["code"]).to eq("tax_user_id_required")

      expect do
        post "/api/v1/admin/users", params: {
          user: {
            email: "with-companies@example.test",
            name: "With Companies",
            role: "tax_only",
            tax_role: "employee",
            tax_user_id: 5203,
            company_ids: [ client_company.id ]
          }
        }
      end.to change(User, :count).by(0).and change(TaxStaffAccessGrant, :count).by(0)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["code"]).to eq("tax_only_cannot_have_company_assignments")
    end

    it "atomically creates the tax_only user and active TaxStaffAccessGrant and returns active_tax_staff_access_grant" do
      expect do
        post "/api/v1/admin/users", params: {
          user: {
            email: "users-endpoint-tax@example.test",
            name: "Users Endpoint Tax",
            role: "tax_only",
            tax_role: "employee",
            tax_user_id: 5202,
            company_ids: []
          }
        }
      end.to change(User, :count).by(1).and change(TaxStaffAccessGrant, :count).by(1)

      expect(response).to have_http_status(:created)
      data = response.parsed_body.fetch("data")
      expect(data["role"]).to eq("tax_only")
      expect(data["assigned_company_ids"]).to be_nil
      expect(data["active_tax_staff_access_grant"]).to include(
        "tax_role" => "employee",
        "tax_user_id" => 5202,
        "status" => "active"
      )
    end
  end

  describe "end-to-end first-time tax_only Clerk binding, MFA enforcement, and Tax verify" do
    before do
      allow_any_instance_of(ClerkTokenVerifier).to receive(:fetch_jwks).and_return([ jwk_hash ])
    end

    it "blocks pending/un-enrolled tax_only user until MFA + Clerk binding complete, then authorizes Tax verify while blocking Payroll" do
      captured_nonce = nil
      allow(clerk_provider).to receive(:create_invitation) do |public_metadata:, **|
        captured_nonce = public_metadata.fetch(:payroll_invite_nonce)
        {
          success: true,
          invitation_id: "inv_e2e_tax_1",
          url: "https://clerk.payroll.example.test/v1/tickets/accept?ticket=tk_e2e_tax_1"
        }
      end

      post "/api/v1/admin/tax_staff_access_grants/invite", params: {
        email: "first-time-tax@example.test",
        name: "First Time Tax",
        tax_role: "employee",
        tax_user_id: 7701
      }
      expect(response).to have_http_status(:created)
      invited_user = User.find(response.parsed_body.dig("user", "id"))
      grant = TaxStaffAccessGrant.find(response.parsed_body.dig("data", "id"))

      # 1. Pending clerk_id cannot pass Tax verify (401 invalid_identity).
      post_tax_verify(token: mint_jwt(sub: invited_user.clerk_id, azp: tax_origin))
      expect(response).to have_http_status(:unauthorized)
      expect(response.parsed_body["code"]).to eq("invalid_identity")

      # 2. Real Clerk sub BEFORE binding cannot pass Tax verify (403 payroll_account_unbound) — never rebinds by email!
      post_tax_verify(token: mint_jwt(sub: "user_new_tax_real_1", azp: tax_origin))
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("payroll_account_unbound")

      # Switch to real Clerk JWT auth for Payroll endpoints
      allow_any_instance_of(ApplicationController).to receive(:auth_disabled?).and_return(false)
      allow_any_instance_of(ApplicationController).to receive(:current_user).and_call_original

      # 3. Same-email attacker without valid nonce cannot bind on /api/v1/auth/me.
      allow(clerk_provider).to receive(:fetch_user).with("user_same_email_attacker").and_return(
        "id" => "user_same_email_attacker",
        "email_addresses" => [ { "id" => "em_1", "email_address" => invited_user.email, "verification" => { "status" => "verified" } } ],
        "primary_email_address_id" => "em_1",
        "public_metadata" => {}
      )
      get "/api/v1/auth/me", headers: {
        "Authorization" => "Bearer #{mint_jwt(sub: 'user_same_email_attacker', azp: payroll_origin)}"
      }
      expect(response).to have_http_status(:unauthorized)
      expect(response.parsed_body["code"]).to eq("payroll_account_unbound")
      expect(invited_user.reload.clerk_id).to start_with("pending_")

      # 4. Invited Clerk user BEFORE MFA enrollment: refused binding, refused Payroll routes, refused Tax verify.
      allow(clerk_provider).to receive(:fetch_user).with("user_new_tax_real_1").and_return(
        "id" => "user_new_tax_real_1",
        "public_metadata" => {
          "payroll_user_id" => invited_user.id,
          "payroll_invite_nonce" => captured_nonce
        }
      )
      allow(clerk_provider).to receive(:invitation_status).with("inv_e2e_tax_1").and_return("accepted")

      no_mfa_payroll_jwt = mint_jwt(sub: "user_new_tax_real_1", azp: payroll_origin, two_factor_enabled: false, fva: [ 0, -1 ])
      get "/api/v1/auth/me", headers: { "Authorization" => "Bearer #{no_mfa_payroll_jwt}" }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("mfa_required" => true, "mfa_verified" => false, "code" => "mfa_enrollment_required")
      expect(invited_user.reload.clerk_id).to start_with("pending_")

      # Non-bootstrap Payroll route refuses with 403 before MFA enrollment
      get "/api/v1/admin/employees", headers: { "Authorization" => "Bearer #{no_mfa_payroll_jwt}" }
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("mfa_enrollment_required")

      # Tax verify refuses with 403 before MFA enrollment
      post_tax_verify(token: mint_jwt(sub: "user_new_tax_real_1", azp: tax_origin, two_factor_enabled: false, fva: [ 0, -1 ]))
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("mfa_enrollment_required")

      # Tax verify refuses with 403 mfa_required if enrolled but second factor not verified in session
      post_tax_verify(token: mint_jwt(sub: "user_new_tax_real_1", azp: tax_origin, two_factor_enabled: true, fva: [ 0, -1 ]))
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("mfa_required")

      # 5. Once MFA is enrolled & verified, /api/v1/auth/me binds clerk_id and returns tax_staff_entrance_url
      mfa_payroll_jwt = mint_jwt(sub: "user_new_tax_real_1", azp: payroll_origin, two_factor_enabled: true, fva: [ 0, 0 ])
      get "/api/v1/auth/me", headers: { "Authorization" => "Bearer #{mfa_payroll_jwt}" }
      expect(response).to have_http_status(:ok)
      expect(invited_user.reload).to have_attributes(
        clerk_id: "user_new_tax_real_1",
        invitation_status: "accepted",
        invite_nonce_digest: nil
      )
      expect(response.parsed_body["roles"]).to eq("staff" => false, "client" => false, "employee_links_count" => 0, "tax_staff" => true,
        "tax_workspace_active" => false, "tax_client_links_count" => 0)
      expect(response.parsed_body.dig("user", "tax_staff_entrance_url")).to eq("#{tax_origin}/staff/sign-in")
      expect(response.parsed_body).to include("mfa_required" => true, "mfa_verified" => true)

      # Still blocked from Payroll console, client portal, and any unowned employee portal link/grant
      get "/api/v1/admin/employees", headers: { "Authorization" => "Bearer #{mfa_payroll_jwt}" }
      expect(response).to have_http_status(:forbidden)
      get "/api/v1/client/employees", headers: { "Authorization" => "Bearer #{mfa_payroll_jwt}" }
      expect(response).to have_http_status(:forbidden)
      get "/api/v1/employee/links", headers: { "Authorization" => "Bearer #{mfa_payroll_jwt}" }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to eq("links" => [])
      get "/api/v1/employee/context", headers: { "Authorization" => "Bearer #{mfa_payroll_jwt}", "X-Employee-Link-Id" => "1" }
      expect(response).to have_http_status(:not_found)
      get "/api/v1/employee/time_only", headers: { "Authorization" => "Bearer #{mfa_payroll_jwt}", "X-Time-Only-Grant-Id" => "1" }
      expect(response).to have_http_status(:not_found)

      # 6. Tax verify now succeeds with exact tax_role and tax_user_id!
      post_tax_verify(token: mint_jwt(sub: "user_new_tax_real_1", azp: tax_origin, two_factor_enabled: true, fva: [ 0, 0 ]))
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include(
        "authorized" => true,
        "clerk_id" => "user_new_tax_real_1",
        "payroll_user_id" => invited_user.id,
        "grant_id" => grant.id,
        "tax_role" => "employee",
        "tax_user_id" => 7701,
        "mfa_verified" => true
      )
    end
  end

  describe "issuer-scoped role changes and Payroll role removal preserving valid Tax grant" do
    before do
      allow_any_instance_of(ClerkTokenVerifier).to receive(:fetch_jwks).and_return([ jwk_hash ])
    end

    it "preserves active Tax grant, clears company assignments, and records preserved grant in security AuditLog when removing Payroll role (-> tax_only)" do
      staff = create(:user, organization: organization, company: company, role: :accountant, clerk_id: "user_dual_acct_868")
      create(:company_assignment, user: staff, company: client_company)
      grant = TaxStaffAccessGrant.create!(
        organization: organization,
        user: staff,
        tax_role: "admin",
        tax_user_id: 8801,
        status: "active",
        granted_by: org_admin,
        granted_at: Time.current
      )

      # Refuses assigning Payroll companies while transitioning to tax_only
      patch "/api/v1/admin/users/#{staff.id}", params: {
        user: { role: "tax_only", company_ids: [ client_company.id ] }
      }
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["code"]).to eq("tax_only_cannot_have_company_assignments")
      expect(staff.reload.role).to eq("accountant")

      # Transitioning accountant -> tax_only clears company assignments and preserves active Tax grant
      patch "/api/v1/admin/users/#{staff.id}", params: { user: { role: "tax_only" } }
      expect(response).to have_http_status(:ok)

      staff.reload
      expect(staff.role).to eq("tax_only")
      expect(staff.company_assignments).to be_empty
      expect(staff.accessible_company_ids).to eq([])
      expect(grant.reload).to be_active

      # CompanyAssignment model also refuses direct creation for tax_only users
      bad_assignment = CompanyAssignment.new(user: staff, company: client_company)
      expect(bad_assignment).not_to be_valid
      expect(bad_assignment.errors[:user].join).to include("tax_only")

      # Security AuditLog records before/after roles, cleared assignments, and preserved tax_staff_access_grant_id
      audit = AuditLog.where(action: "users#updated", record_id: staff.id).order(:id).last
      expect(audit.event_category).to eq("security")
      expect(audit.metadata.dig("before_values", "role")).to eq("accountant")
      expect(audit.metadata.dig("after_values", "role")).to eq("tax_only")
      expect(audit.metadata.dig("before_values", "assigned_company_ids")).to eq([ client_company.id ])
      expect(audit.metadata.dig("after_values", "assigned_company_ids")).to eq([])
      expect(audit.metadata["tax_staff_access_grant_id"]).to eq(grant.id)
      expect(audit.metadata).not_to have_key("preserved_tax_staff_access_grant_id")
      expect(audit.metadata["preserved_tax_role"]).to eq("admin")

      # Preserved Tax grant still verifies via internal endpoint
      post_tax_verify(token: mint_jwt(sub: staff.clerk_id, azp: tax_origin))
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("authorized" => true, "grant_id" => grant.id, "tax_role" => "admin", "tax_user_id" => 8801)
    end

    it "preserves an active Tax grant and records AuditLog when switching tax_only -> Payroll staff role" do
      tax_staff = create(:user, organization: organization, company: company, role: :tax_only, clerk_id: "user_tax_to_acct_868")
      grant = TaxStaffAccessGrant.create!(
        organization: organization,
        user: tax_staff,
        tax_role: "employee",
        tax_user_id: 8802,
        status: "active",
        granted_by: org_admin,
        granted_at: Time.current
      )

      patch "/api/v1/admin/users/#{tax_staff.id}", params: {
        user: { role: "accountant", company_ids: [ client_company.id ] }
      }
      expect(response).to have_http_status(:ok)

      tax_staff.reload
      expect(tax_staff.role).to eq("accountant")
      expect(tax_staff.accessible_company_ids).to eq([ client_company.id ])
      expect(grant.reload).to be_active

      audit = AuditLog.where(action: "users#updated", record_id: tax_staff.id).order(:id).last
      expect(audit.event_category).to eq("security")
      expect(audit.metadata.dig("before_values", "role")).to eq("tax_only")
      expect(audit.metadata.dig("after_values", "role")).to eq("accountant")
      expect(audit.metadata["tax_staff_access_grant_id"]).to eq(grant.id)
      expect(audit.metadata).not_to have_key("preserved_tax_staff_access_grant_id")

      post_tax_verify(token: mint_jwt(sub: tax_staff.clerk_id, azp: tax_origin))
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("authorized" => true, "grant_id" => grant.id, "tax_role" => "employee")
    end

    it "audits refusal of staff->client change with active Tax grant, permits after revoke without resurrecting grant, and never auto-grants on client->staff" do
      staff = create(:user, organization: organization, company: company, role: :accountant, clerk_id: "user_staff_client_868")
      grant = TaxStaffAccessGrant.create!(
        organization: organization,
        user: staff,
        tax_role: "admin",
        tax_user_id: 8803,
        status: "active",
        granted_by: org_admin,
        granted_at: Time.current
      )

      # Refused while active grant exists, with security AuditLog recorded
      expect do
        patch "/api/v1/admin/users/#{staff.id}", params: { user: { role: "client", company_ids: [ client_company.id ] } }
      end.to change(AuditLog.where(action: "users#role_change_refused", record_id: staff.id), :count).by(1)

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["code"]).to eq("active_tax_staff_grant_exists")
      expect(staff.reload.role).to eq("accountant")

      refusal_log = AuditLog.where(action: "users#role_change_refused", record_id: staff.id).order(:id).last
      expect(refusal_log.event_category).to eq("security")
      expect(refusal_log.metadata).to include(
        "requested_role" => "client",
        "reason" => "active_tax_staff_grant_exists",
        "tax_staff_access_grant_id" => grant.id
      )

      # Explicitly revoke the grant -> role change to client succeeds
      post "/api/v1/admin/tax_staff_access_grants/#{grant.id}/revoke", params: { revocation_reason: "Moving to client portal" }
      expect(response).to have_http_status(:ok)

      patch "/api/v1/admin/users/#{staff.id}", params: { user: { role: "client", company_ids: [ client_company.id ] } }
      expect(response).to have_http_status(:ok)
      expect(staff.reload.role).to eq("client")

      # Revoked grant cannot be updated/resurrected while client (role_not_eligible)
      # nor after switching back to staff (grant_revoked)
      patch "/api/v1/admin/tax_staff_access_grants/#{grant.id}", params: { tax_role: "employee" }
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["code"]).to eq("role_not_eligible")

      # Changing client back to staff (accountant or tax_only) NEVER automatically grants Tax access or resurrects prior grant
      patch "/api/v1/admin/users/#{staff.id}", params: { user: { role: "accountant", company_ids: [ client_company.id ] } }
      expect(response).to have_http_status(:ok)
      expect(TaxStaffAccessGrant.active.where(user: staff)).to be_empty
      expect(grant.reload).to be_revoked

      patch "/api/v1/admin/tax_staff_access_grants/#{grant.id}", params: { tax_role: "employee" }
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["code"]).to eq("grant_revoked")

      post_tax_verify(token: mint_jwt(sub: staff.clerk_id, azp: tax_origin))
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("tax_grant_revoked")

      # Refuses changing accountant/manager/client -> tax_only without an active TaxStaffAccessGrant
      # so an admin cannot strand an account with zero Payroll and zero Tax access.
      [ accountant, manager ].each do |staff_without_grant|
        patch "/api/v1/admin/users/#{staff_without_grant.id}", params: { user: { role: "tax_only" } }
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body["code"]).to eq("tax_grant_required")
        expect(staff_without_grant.reload.role).not_to eq("tax_only")
      end

      fresh_client = create(:user, organization: organization, company: company, role: :client, clerk_id: "user_fresh_client_868")
      create(:company_assignment, user: fresh_client, company: client_company)

      patch "/api/v1/admin/users/#{fresh_client.id}", params: { user: { role: "tax_only" } }
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["code"]).to eq("tax_grant_required")
      expect(fresh_client.reload.role).to eq("client")
      expect(TaxStaffAccessGrant.where(user: fresh_client)).to be_empty

      # Moving client -> staff never auto-grants Tax access; explicit grant then allows switching to tax_only.
      patch "/api/v1/admin/users/#{fresh_client.id}", params: { user: { role: "accountant", company_ids: [ client_company.id ] } }
      expect(response).to have_http_status(:ok)
      expect(TaxStaffAccessGrant.where(user: fresh_client)).to be_empty

      post_tax_verify(token: mint_jwt(sub: fresh_client.clerk_id, azp: tax_origin))
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("tax_grant_missing")

      post "/api/v1/admin/tax_staff_access_grants", params: { user_id: fresh_client.id, tax_role: "employee", tax_user_id: 8804 }
      expect(response).to have_http_status(:created)

      patch "/api/v1/admin/users/#{fresh_client.id}", params: { user: { role: "tax_only" } }
      expect(response).to have_http_status(:ok)
      expect(fresh_client.reload.role).to eq("tax_only")
      expect(fresh_client.company_assignments).to be_empty

      post_tax_verify(token: mint_jwt(sub: fresh_client.clerk_id, azp: tax_origin))
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("authorized" => true, "tax_role" => "employee", "tax_user_id" => 8804)
    end

    it "leaves an otherwise valid Payroll role and company assignments intact when revoking a TaxStaffAccessGrant" do
      mgr = create(:user, organization: organization, company: company, role: :manager, clerk_id: "user_mgr_keep_868")
      assignment = create(:company_assignment, user: mgr, company: client_company)

      post "/api/v1/admin/tax_staff_access_grants", params: { user_id: mgr.id, tax_role: "employee" }
      expect(response).to have_http_status(:created)
      grant_id = response.parsed_body.dig("data", "id")

      post "/api/v1/admin/tax_staff_access_grants/#{grant_id}/revoke", params: { revocation_reason: "End Tax access only" }
      expect(response).to have_http_status(:ok)

      expect(mgr.reload.role).to eq("manager")
      expect(mgr.active?).to be(true)
      expect(mgr.accessible_company_ids).to eq([ client_company.id ])
      expect(assignment.reload).to be_persisted

      post_tax_verify(token: mint_jwt(sub: mgr.clerk_id, azp: tax_origin))
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("tax_grant_revoked")
    end

    it "updates tax_role and tax_user_id on an active grant, refuses clearing tax_user_id for tax_only, and returns active_tax_staff_access_grant on users index" do
      tax_staff = create(:user, organization: organization, company: company, role: :tax_only, clerk_id: "user_tax_edit_868")
      grant = TaxStaffAccessGrant.create!(
        organization: organization,
        user: tax_staff,
        tax_role: "employee",
        tax_user_id: 8910,
        status: "active",
        granted_by: org_admin,
        granted_at: Time.current
      )

      patch "/api/v1/admin/tax_staff_access_grants/#{grant.id}", params: {
        tax_staff_access_grant: { tax_role: "admin", tax_user_id: 8911 }
      }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("data", "tax_role")).to eq("admin")
      expect(response.parsed_body.dig("data", "tax_user_id")).to eq(8911)

      patch "/api/v1/admin/tax_staff_access_grants/#{grant.id}", params: {
        tax_staff_access_grant: { tax_user_id: "" }
      }
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["code"]).to eq("tax_user_id_required")
      expect(grant.reload.tax_user_id).to eq(8911)

      get "/api/v1/admin/users"
      expect(response).to have_http_status(:ok)
      row = response.parsed_body.fetch("data").find { |u| u["id"] == tax_staff.id }
      expect(row["active_tax_staff_access_grant"]).to include(
        "id" => grant.id,
        "tax_role" => "admin",
        "tax_user_id" => 8911,
        "status" => "active"
      )
    end

    it "falls back to TAX_STAFF_ALLOWED_ORIGINS + /staff/sign-in on /api/v1/auth/me when TAX_STAFF_ENTRANCE_URL is unset" do
      ENV.delete("TAX_STAFF_ENTRANCE_URL")
      tax_staff = create(:user, organization: organization, company: company, role: :tax_only, clerk_id: "user_tax_fallback_868")
      TaxStaffAccessGrant.create!(
        organization: organization,
        user: tax_staff,
        tax_role: "employee",
        tax_user_id: 8912,
        status: "active",
        granted_by: org_admin,
        granted_at: Time.current
      )

      allow_any_instance_of(ApplicationController).to receive(:auth_disabled?).and_return(false)
      allow_any_instance_of(ApplicationController).to receive(:current_user).and_call_original

      get "/api/v1/auth/me", headers: {
        "Authorization" => "Bearer #{mint_jwt(sub: tax_staff.clerk_id, azp: payroll_origin, two_factor_enabled: true, fva: [ 0, 0 ])}"
      }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("user", "tax_staff_entrance_url")).to eq("#{tax_origin}/staff/sign-in")
    end

    it "omits the legacy entrance on /api/v1/auth/me once shared login is retired or the native Tax master is on" do
      tax_staff = create(:user, organization: organization, company: company, role: :tax_only, clerk_id: "user_tax_retired_868")
      TaxStaffAccessGrant.create!(
        organization: organization,
        user: tax_staff,
        tax_role: "employee",
        tax_user_id: 8913,
        status: "active",
        granted_by: org_admin,
        granted_at: Time.current
      )
      allow_any_instance_of(ApplicationController).to receive(:auth_disabled?).and_return(false)
      allow_any_instance_of(ApplicationController).to receive(:current_user).and_call_original
      me = lambda do
        get "/api/v1/auth/me", headers: {
          "Authorization" => "Bearer #{mint_jwt(sub: tax_staff.clerk_id, azp: payroll_origin, two_factor_enabled: true, fva: [ 0, 0 ])}"
        }
        expect(response).to have_http_status(:ok)
        response.parsed_body.fetch("user")
      end

      expect(me.call).to include("tax_staff_entrance_url" => "#{tax_origin}/staff/sign-in")

      native_clock_master_on!(organization)
      expect(me.call).not_to have_key("tax_staff_entrance_url")

      native_clock_master_off!(organization, actor: org_admin)
      expect(me.call).to include("tax_staff_entrance_url" => "#{tax_origin}/staff/sign-in")

      TenantScope.as_system(reason: "Spec retire shared login") { organization.update!(tax_staff_shared_login_enabled: false) }
      expect(me.call).not_to have_key("tax_staff_entrance_url")
    end

    it "atomically rolls back user role and company assignments when nested tax_staff_access_grant collides on tax_user_id" do
      mgr = create(:user, organization: organization, company: company, role: :manager, clerk_id: "user_atomic_rollback_868")
      assignment = create(:company_assignment, user: mgr, company: client_company)
      mgr_grant = TaxStaffAccessGrant.create!(
        organization: organization,
        user: mgr,
        tax_role: "employee",
        tax_user_id: 8920,
        status: "active",
        granted_by: org_admin,
        granted_at: Time.current
      )

      other_staff = create(:user, organization: organization, company: company, role: :tax_only, clerk_id: "user_atomic_collision_868")
      TaxStaffAccessGrant.create!(
        organization: organization,
        user: other_staff,
        tax_role: "admin",
        tax_user_id: 8921,
        status: "active",
        granted_by: org_admin,
        granted_at: Time.current
      )

      patch "/api/v1/admin/users/#{mgr.id}", params: {
        user: {
          name: "Should Roll Back",
          role: "tax_only",
          company_ids: [],
          tax_staff_access_grant: {
            tax_role: "admin",
            tax_user_id: 8921,
            expected_updated_at: mgr_grant.updated_at.iso8601(6)
          }
        }
      }

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("tax_user_already_bound")

      mgr.reload
      expect(mgr.role).to eq("manager")
      expect(mgr.name).not_to eq("Should Roll Back")
      expect(mgr.accessible_company_ids).to eq([ client_company.id ])
      expect(assignment.reload).to be_persisted
      expect(mgr_grant.reload.tax_role).to eq("employee")
      expect(mgr_grant.tax_user_id).to eq(8920)
    end

    it "atomically updates user role and nested tax_staff_access_grant on matching expected_updated_at and refuses stale expected_updated_at" do
      mgr = create(:user, organization: organization, company: company, role: :manager, clerk_id: "user_atomic_stale_868")
      create(:company_assignment, user: mgr, company: client_company)
      mgr_grant = TaxStaffAccessGrant.create!(
        organization: organization,
        user: mgr,
        tax_role: "employee",
        tax_user_id: 8930,
        status: "active",
        granted_by: org_admin,
        granted_at: Time.current
      )
      stale_timestamp = (mgr_grant.updated_at - 10.seconds).iso8601(6)

      # Stale expected_updated_at returns 409 and rolls back user changes
      patch "/api/v1/admin/users/#{mgr.id}", params: {
        user: {
          role: "tax_only",
          company_ids: [],
          tax_staff_access_grant: {
            tax_role: "admin",
            tax_user_id: 8931,
            expected_updated_at: stale_timestamp
          }
        }
      }
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("stale_tax_staff_access_grant")
      expect(mgr.reload.role).to eq("manager")
      expect(mgr.accessible_company_ids).to eq([ client_company.id ])
      expect(mgr_grant.reload.tax_role).to eq("employee")
      expect(mgr_grant.tax_user_id).to eq(8930)

      # Matching expected_updated_at commits both user and grant atomically
      patch "/api/v1/admin/users/#{mgr.id}", params: {
        user: {
          role: "tax_only",
          company_ids: [],
          tax_staff_access_grant: {
            tax_role: "admin",
            tax_user_id: 8931,
            expected_updated_at: mgr_grant.updated_at.iso8601(6)
          }
        }
      }
      expect(response).to have_http_status(:ok)
      expect(mgr.reload.role).to eq("tax_only")
      expect(mgr.accessible_company_ids).to eq([])
      expect(mgr_grant.reload.tax_role).to eq("admin")
      expect(mgr_grant.tax_user_id).to eq(8931)
      expect(response.parsed_body.dig("data", "active_tax_staff_access_grant")).to include(
        "id" => mgr_grant.id,
        "tax_role" => "admin",
        "tax_user_id" => 8931,
        "updated_at" => mgr_grant.updated_at.iso8601(6)
      )
    end

    it "rejects out-of-range bigint tax_user_id with 422 invalid_tax_user_id instead of 500 RangeError" do
      expect(clerk_provider).not_to receive(:create_invitation)

      expect do
        post "/api/v1/admin/tax_staff_access_grants/invite", params: {
          email: "overflow-tax-id@example.test",
          name: "Overflow User",
          tax_role: "employee",
          tax_user_id: "9223372036854775808"
        }
      end.to change(User, :count).by(0).and change(TaxStaffAccessGrant, :count).by(0)

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["code"]).to eq("invalid_tax_user_id")
    end

    it "refuses changing an existing accountant to tax_only when their active grant has no tax_user_id and rolls back role and companies atomically" do
      acct = create(:user, organization: organization, company: company, role: :accountant, clerk_id: "user_acct_blank_tax_id_868")
      assignment = create(:company_assignment, user: acct, company: client_company)
      grant = TaxStaffAccessGrant.create!(
        organization: organization,
        user: acct,
        tax_role: "employee",
        tax_user_id: nil,
        status: "active",
        granted_by: org_admin,
        granted_at: Time.current
      )

      patch "/api/v1/admin/users/#{acct.id}", params: {
        user: { role: "tax_only", company_ids: [] }
      }

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["code"]).to eq("tax_user_id_required")
      expect(response.parsed_body["error"]).to eq("Tax User ID is required when assigning a Tax-only staff role.")

      acct.reload
      expect(acct.role).to eq("accountant")
      expect(acct.accessible_company_ids).to eq([ client_company.id ])
      expect(assignment.reload).to be_persisted
      expect(grant.reload.tax_user_id).to be_nil
    end
  end
end
