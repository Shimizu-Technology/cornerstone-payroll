# frozen_string_literal: true

require "rails_helper"

RSpec.describe "tax_client identity, default-deny allowlist, CORS, and portal azp fencing", type: :request do
  let(:base_domain) { "portal-base.example.test" }
  let(:organization) { create(:organization, name: "Island Tax Practice", portal_host_label: "island-tax") }
  let(:company) { create(:company, organization: organization) }
  let(:org_admin) { create(:user, organization: organization, company: company, role: :org_admin, clerk_id: "user_p301_org_admin") }
  let(:super_admin) { create(:user, organization: organization, company: company, role: :super_admin, clerk_id: "user_p301_super_admin") }
  let(:tax_client) do
    create(
      :user,
      organization: organization,
      company: nil,
      role: :tax_client,
      name: "Confidential Taxpayer",
      email: "taxpayer.synthetic@example.test",
      clerk_id: "user_p301_tax_client"
    )
  end

  let(:issuer) { "https://clerk.example.test" }
  let(:payroll_origin) { "https://payroll.example.test" }
  let(:portal_origin) { "https://island-tax.portal.#{base_domain}" }
  let(:signing_key) { OpenSSL::PKey::RSA.generate(2048) }
  let(:jwk) { JWT::JWK.new(signing_key) }
  let(:jwks_fetch) { ->(_uri) { [ 200, { "keys" => [ jwk.export.deep_stringify_keys ] } ] } }

  around do |example|
    previous_domain = ENV["TAX_PORTAL_BASE_DOMAIN"]
    previous_mfa = ENV["REQUIRE_MFA"]
    ENV["TAX_PORTAL_BASE_DOMAIN"] = base_domain
    ENV["REQUIRE_MFA"] = "false"
    TaxPortalOriginRegistry.invalidate!
    example.run
  ensure
    ENV["TAX_PORTAL_BASE_DOMAIN"] = previous_domain
    ENV["REQUIRE_MFA"] = previous_mfa
    TaxPortalOriginRegistry.invalidate!
  end

  def activate_client_portal!
    OrganizationModuleSwitch.create!(
      organization: organization,
      key: OrganizationModuleSwitch::TAX_PRACTICE_CLIENT_PORTAL_KEY,
      turned_on_at: Time.current,
      turned_on_by: org_admin
    )
  end

  def stub_clerk_verifier!
    verifier = ClerkTokenVerifier.new(
      env: {
        "CLERK_ISSUER" => issuer,
        "CLERK_AUTHORIZED_PARTIES" => payroll_origin,
        "TAX_PORTAL_BASE_DOMAIN" => base_domain
      },
      cache: ActiveSupport::Cache::MemoryStore.new,
      http_get: jwks_fetch
    )
    allow(ClerkTokenVerifier).to receive(:new).and_return(verifier)
    allow_any_instance_of(ApplicationController).to receive(:auth_disabled?).and_return(false)
  end

  def auth_headers(user:, azp: payroll_origin, fva: [ 0, 0 ], two_factor_enabled: true, sid: "sess_p301_valid")
    token = JWT.encode(
      {
        sub: user.clerk_id,
        iss: issuer,
        azp: azp,
        exp: 5.minutes.from_now.to_i,
        iat: Time.current.to_i,
        sid: sid,
        fva: fva,
        two_factor_enabled: two_factor_enabled
      },
      signing_key,
      "RS256",
      kid: jwk.kid
    )
    {
      "Authorization" => "Bearer #{token}",
      "Origin" => azp,
      "REMOTE_ADDR" => "192.0.2.50",
      "User-Agent" => "p3.01 spec"
    }
  end

  def read_tax_audit_logs
    TenantScope.as_tax_system(reason: "Verify tax_client security audit logs in spec", actor: "rspec") do
      TaxAuditLog.where(organization_id: organization.id).order(:id).to_a
    end
  end

  describe "tax_client exclusions and 5 security primitives" do
    it "allows tax_client without company_id and enforces empty company scope and non-assignability" do
      expect(tax_client.company_id).to be_nil
      expect(tax_client.accessible_company_ids).to eq([])
      expect(tax_client.can_access_company?(company.id)).to be(false)

      assignment = CompanyAssignment.new(user: tax_client, company: company)
      expect(assignment).not_to be_valid
      expect(assignment.errors[:user]).to include("with tax_client role cannot be assigned to payroll companies")
    end

    it "excludes tax_client from billable staff seats, UsersController#manageable_users, PayrollInvitation, and Tax staff grants" do
      org_admin
      tax_client

      expect(PlatformEntitlements::Capacity.billable_staff_seat_count(organization)).to eq(1)
      expect(PlatformEntitlements::Capacity.billable_staff(organization).pluck(:id)).not_to include(tax_client.id)

      # UsersController excludes tax_client for both org_admin and super_admin.
      [ org_admin, super_admin ].each do |admin_actor|
        allow_any_instance_of(ApplicationController).to receive(:auth_disabled?).and_return(true)
        allow_any_instance_of(ApplicationController).to receive(:current_user).and_return(admin_actor)
        allow_any_instance_of(ApplicationController).to receive(:current_user_id).and_return(admin_actor.id)

        get "/api/v1/admin/users"
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.fetch("data").pluck("id")).not_to include(tax_client.id)

        get "/api/v1/admin/users/#{tax_client.id}"
        expect(response).to have_http_status(:not_found)
      end

      # PayrollInvitation refuses recovery, sending, and metadata binding for tax_client.
      pending_tax_client = create(
        :user,
        organization: organization,
        company: nil,
        role: :tax_client,
        clerk_id: "pending_tax_client_1",
        invitation_status: "pending",
        clerk_invitation_id: "inv_tc_1",
        invite_nonce_digest: Digest::SHA256.hexdigest("a" * 64),
        invite_nonce_expires_at: 1.day.from_now
      )
      expect(PayrollInvitation.recoverable_by?(pending_tax_client, super_admin)).to be(false)
      expect(PayrollInvitation.recoverable_by?(pending_tax_client, org_admin)).to be(false)

      fake_clerk = instance_double(
        ClerkInvitationService,
        configured?: true,
        fetch_user: {
          "public_metadata" => {
            "payroll_user_id" => pending_tax_client.id,
            "payroll_invite_nonce" => "a" * 64
          }
        }
      )
      invitation = PayrollInvitation.new(clerk: fake_clerk)
      expect(invitation.bind_from_metadata("user_bound_tc", request: instance_double(ActionDispatch::Request))).to be_nil
      expect(invitation.send_invite(pending_tax_client, redirect_url: "https://example.test", actor: super_admin)[:success]).to be(false)

      # TaxStaffAccess::GrantService refuses tax_client and portal_employee.
      expect(TaxStaffAccess::GrantService::INELIGIBLE_USER_ROLES).to include("tax_client", "portal_employee")
      expect {
        TaxStaffAccess::GrantService.new(
          actor: org_admin,
          session_claims: { "iat" => Time.current.to_i, "fva" => [ 0, 0 ], "two_factor_enabled" => true }
        ).grant!(organization_id: organization.id, user_id: tax_client.id, tax_role: "employee")
      }.to raise_error(TaxStaffAccess::GrantService::Error)
    end

    it "classifies tax_client in AuditActor, excludes tax_client rows from AuditLogAccessScope, and enforces mandatory MFA" do
      expect(AuditActor::TYPES).to include("tax_client")
      expect(AuditActor.for_user(tax_client)).to have_attributes(type: "tax_client", role: "tax_client", id: tax_client.id.to_s)

      expect(MfaPolicy.required_for?(user: tax_client, env: { "REQUIRE_MFA" => "false" })).to be(true)
      expect(MfaPolicy.required_for?(user: org_admin, env: { "REQUIRE_MFA" => "false" })).to be(false)
      expect(MfaPolicy.required_for?(user: org_admin, env: { "REQUIRE_MFA" => "false" }, surface: :tax_portal)).to be(true)

      expect(SharedIdentity::SessionFence.enforced_for?(tax_client)).to be(true)

      # AuditLog fails closed if anything tries to record a tax_client actor into Payroll audit_logs.
      expect {
        TenantScope.as_system(reason: "Verify AuditLog refuses tax_client actors") do
          AuditLog.record!(
            user: tax_client,
            organization_id: organization.id,
            company_id: nil,
            action: "authentication#signed_in",
            record_type: "users",
            record_id: tax_client.id,
            subject_name: tax_client.name,
            event_category: "security"
          )
        end
      }.to raise_error(ActiveRecord::RecordInvalid, /tax_audit_logs/)

      # Defense-in-depth: even if a raw tax_client AuditLog row existed, AuditLogAccessScope hides it.
      TenantScope.as_system(reason: "Seed synthetic raw audit row for scope check") do
        AuditLog.insert_all!([
          {
            user_id: tax_client.id,
            organization_id: organization.id,
            company_id: nil,
            action: "authentication#signed_in",
            record_type: "users",
            record_id: tax_client.id,
            subject_name: tax_client.name,
            event_category: "security",
            actor_type: "tax_client",
            actor_id: tax_client.id.to_s,
            actor_name: tax_client.name,
            actor_role: "tax_client",
            metadata: {},
            created_at: Time.current
          }
        ])
      end

      visible_to_org_admin = AuditLogAccessScope.new(
        user: org_admin, current_company_id: company.id, requested_company_id: nil, company_header_present: false
      ).call
      expect(visible_to_org_admin.where(actor_type: "tax_client")).to be_empty
    end
  end

  describe "default-deny route allowlist, mandatory MFA, session fence, and tax_audit_logs routing" do
    before do
      stub_clerk_verifier!
    end

    it "permits tax_client on GET /api/v1/auth/me with MFA and records sign-in only in tax_audit_logs" do
      activate_client_portal!

      expect {
        get "/api/v1/auth/me", headers: auth_headers(user: tax_client, azp: portal_origin)
      }.not_to change { AuditLog.where(user_id: tax_client.id).count }

      expect(response).to have_http_status(:ok), response.body
      body = response.parsed_body
      expect(body.dig("user", "role")).to eq("tax_client")
      expect(body.dig("user", "company_id")).to be_nil
      expect(body.dig("user", "home_company_id")).to be_nil
      expect(body.dig("user", "assigned_company_ids")).to eq([])
      expect(body.dig("roles", "tax_client")).to be(true)
      expect(body.dig("roles", "staff")).to be(false)
      expect(body.dig("roles", "tax_staff")).to be(false)
      expect(body["entitlements"]).to be_nil
      expect(body["mfa_required"]).to be(true)
      expect(body["mfa_verified"]).to be(true)

      logs = read_tax_audit_logs
      expect(logs.last).to have_attributes(
        actor_type: "tax_client",
        actor_user_id: tax_client.id,
        event_category: "security",
        action: "authentication#signed_in",
        outcome: "success"
      )
    end

    it "refuses non-tax_client users and cross-organization tax_clients presenting a portal origin on /api/v1/auth/me" do
      activate_client_portal!

      # Staff user presenting a Tax Portal origin token is refused on /auth/me
      get "/api/v1/auth/me", headers: auth_headers(user: org_admin, azp: portal_origin)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("tax_portal_origin_forbidden")

      # Unbound Clerk user presenting a Tax Portal origin token does not trigger PayrollInvitation binding
      expect(PayrollInvitation).not_to receive(:new)
      unbound_stub = Struct.new(:clerk_id).new("user_unbound_portal_test")
      get "/api/v1/auth/me", headers: auth_headers(user: unbound_stub, azp: portal_origin)
      expect(response).to have_http_status(:unauthorized)

      # tax_client from another organization presenting this organization's portal origin is refused
      other_org = create(:organization, slug: "other-portal-org-#{SecureRandom.hex(4)}")
      other_tax_client = create(
        :user,
        organization: other_org,
        company: nil,
        role: :tax_client,
        name: "Other Org Taxpayer",
        email: "other-org-taxpayer@example.test",
        clerk_id: "user_other_org_tc_#{SecureRandom.hex(4)}"
      )

      get "/api/v1/auth/me", headers: auth_headers(user: other_tax_client, azp: portal_origin)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("tax_portal_origin_forbidden")
    end

    it "denies tax_client without MFA even when REQUIRE_MFA=false and writes denials only to tax_audit_logs" do
      expect {
        get "/api/v1/companies", headers: auth_headers(user: tax_client, fva: [ 1, -1 ], two_factor_enabled: true)
      }.not_to change(AuditLog, :count)

      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("mfa_required")

      logs = read_tax_audit_logs
      expect(logs.last).to have_attributes(
        actor_type: "tax_client",
        actor_user_id: tax_client.id,
        action: "authentication#mfa_required_denied",
        outcome: "denied",
        http_status: 403
      )
      expect(AuditLog.where("subject_name ILIKE ?", "%Confidential Taxpayer%")).to be_empty
    end

    it "returns 403 for tax_client on every Payroll admin, client, employee, heartbeat, cable, and Tax Practice staff route" do
      [
        [ :get, "/api/v1/companies" ],
        [ :get, "/api/v1/admin/users" ],
        [ :get, "/api/v1/admin/finance_books" ],
        [ :get, "/api/v1/client/employees" ],
        [ :get, "/api/v1/employee/context" ],
        [ :post, "/api/v1/activity/heartbeat" ],
        [ :post, "/api/v1/cable_ticket" ],
        [ :get, "/api/v1/form_500s/defaults" ],
        [ :get, "/api/v1/tax_practice/context" ]
      ].each do |verb, path|
        expect {
          public_send(verb, path, headers: auth_headers(user: tax_client))
        }.not_to change(AuditLog, :count)

        expect(response).to have_http_status(:forbidden), "expected 403 for #{verb.upcase} #{path}, got #{response.status}"
        expect(response.parsed_body["code"]).to eq("tax_client_route_forbidden"), "unexpected body for #{path}: #{response.body}"
      end

      logs = read_tax_audit_logs.select { |entry| entry.outcome == "denied" }
      expect(logs.size).to eq(9)
      expect(logs.map(&:actor_type).uniq).to eq([ "tax_client" ])
    end

    it "enforces SharedIdentity::SessionFence for deactivated/reactivated tax_client and audits to tax_audit_logs" do
      tax_client.update_columns(deactivated_at: Time.current)
      allow(SharedIdentity::SessionFence).to receive(:session_created_at).and_return(10.minutes.ago)

      expect {
        get "/api/v1/auth/me", headers: auth_headers(user: tax_client)
      }.not_to change(AuditLog, :count)

      expect(response).to have_http_status(:unauthorized)
      expect(response.parsed_body["code"]).to eq("session_predates_reactivation")

      logs = read_tax_audit_logs
      expect(logs.last).to have_attributes(
        actor_type: "tax_client",
        actor_user_id: tax_client.id,
        action: "authentication#session_fenced",
        outcome: "denied",
        http_status: 401
      )
    end
  end

  describe "hard 403 azp token fence for Tax Client Portal origins" do
    before do
      activate_client_portal!
      stub_clerk_verifier!
    end

    it "refuses Tax Client Portal origin tokens (403) on every Payroll and Tax Practice staff endpoint, even for super_admin" do
      [
        [ :get, "/api/v1/companies" ],
        [ :get, "/api/v1/admin/users" ],
        [ :get, "/api/v1/admin/organizations/#{organization.id}/portal_host" ],
        [ :get, "/api/v1/client/employees" ],
        [ :get, "/api/v1/employee/context" ],
        [ :post, "/api/v1/activity/heartbeat" ],
        [ :post, "/api/v1/cable_ticket" ],
        [ :get, "/api/v1/tax_practice/context" ]
      ].each do |verb, path|
        public_send(verb, path, headers: auth_headers(user: super_admin, azp: portal_origin))
        expect(response).to have_http_status(:forbidden), "expected 403 for #{verb.upcase} #{path}, got #{response.status}"
        expect(response.parsed_body["code"]).to eq("tax_portal_origin_forbidden")
      end

      # /api/v1/auth/me refuses non-tax_client users presenting a portal origin, while permitting the matching tax_client.
      get "/api/v1/auth/me", headers: auth_headers(user: super_admin, azp: portal_origin)
      expect(response).to have_http_status(:forbidden), response.body
      expect(response.parsed_body["code"]).to eq("tax_portal_origin_forbidden")

      get "/api/v1/auth/me", headers: auth_headers(user: tax_client, azp: portal_origin)
      expect(response).to have_http_status(:ok), response.body

      # Internal TaxStaffAccess::Verifier also refuses Tax Client Portal origins.
      result = TaxStaffAccess::Verifier.new(
        token: "unused",
        origin: portal_origin,
        env: {
          "TAX_STAFF_ALLOWED_ORIGINS" => "#{payroll_origin},#{portal_origin}",
          "TAX_PORTAL_BASE_DOMAIN" => base_domain
        }
      ).call
      expect(result.status).to eq(:forbidden)
      expect(result.body[:code]).to eq("origin_not_allowed")
    end
  end

  describe "dynamic credentials: true CORS for Tax Client Portal origins" do
    def preflight(origin:, path:, method: "GET")
      options path, headers: { "Origin" => origin, "Access-Control-Request-Method" => method }
    end

    it "allows CORS strictly on /api/v1/tax_portal/*, /api/v1/auth/me (credentialed) and /api/v1/public/tax_portal_branding (no credentials) when active" do
      # Inactive switch -> refused everywhere.
      preflight(origin: portal_origin, path: "/api/v1/auth/me")
      expect(response.headers["Access-Control-Allow-Origin"]).to be_nil

      activate_client_portal!

      # Allowed paths with credentials: true.
      [
        [ "/api/v1/tax_portal/returns", "GET" ],
        [ "/api/v1/tax_portal/invitations/redeem", "POST" ],
        [ "/api/v1/auth/me", "GET" ]
      ].each do |path, method|
        preflight(origin: portal_origin, path: path, method: method)
        expect(response.headers["Access-Control-Allow-Origin"]).to eq(portal_origin), "expected CORS allow on #{method} #{path}"
        expect(response.headers["Access-Control-Allow-Credentials"]).to eq("true")
      end

      # Public branding (#990) needs no cookies or token, so it never allows credentials.
      preflight(origin: portal_origin, path: "/api/v1/public/tax_portal_branding", method: "GET")
      expect(response.headers["Access-Control-Allow-Origin"]).to eq(portal_origin)
      expect(response.headers["Access-Control-Allow-Credentials"]).to be_nil

      # Disallowed methods on /auth/me and branding.
      preflight(origin: portal_origin, path: "/api/v1/auth/me", method: "POST")
      expect(response.headers["Access-Control-Allow-Origin"]).to be_nil
      preflight(origin: portal_origin, path: "/api/v1/public/tax_portal_branding", method: "POST")
      expect(response.headers["Access-Control-Allow-Origin"]).to be_nil

      # Payroll & Tax Practice staff routes are NEVER CORS-allowed for portal origins.
      [
        "/api/v1/admin/users",
        "/api/v1/companies",
        "/api/v1/client/employees",
        "/api/v1/employee/context",
        "/api/v1/tax_practice/context",
        "/api/v1/finance/context"
      ].each do |path|
        preflight(origin: portal_origin, path: path, method: "GET")
        expect(response.headers["Access-Control-Allow-Origin"]).to be_nil, "unexpected CORS allow on #{path}"
      end

      # Inert when TAX_PORTAL_BASE_DOMAIN is unset.
      ENV["TAX_PORTAL_BASE_DOMAIN"] = nil
      preflight(origin: portal_origin, path: "/api/v1/auth/me", method: "GET")
      expect(response.headers["Access-Control-Allow-Origin"]).to be_nil
    end
  end
end
