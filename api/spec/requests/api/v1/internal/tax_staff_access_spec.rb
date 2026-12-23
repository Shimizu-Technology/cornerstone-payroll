# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Api::V1::Internal::TaxStaffAccess", type: :request do
  let(:rsa_key) { OpenSSL::PKey::RSA.generate(2048) }
  let(:other_rsa_key) { OpenSSL::PKey::RSA.generate(2048) }
  let(:kid) { "tax-staff-verify-kid" }
  let(:jwk_hash) { JWT::JWK.new(rsa_key, kid).export.stringify_keys }
  let(:payroll_issuer) { "https://clerk.payroll.example.test" }
  let(:tax_origin) { "https://tax.example.test" }
  let(:shared_secret) { "s" * 40 }

  let(:organization) { create(:organization, name: "Cornerstone Tax Org", tax_staff_shared_login_enabled: true) }
  let(:company) { create(:company, organization: organization, subdomain_slug: "alpha-tax-test") }
  let(:user) do
    create(
      :user,
      organization: organization,
      company: company,
      role: :tax_only,
      clerk_id: "user_tax_verified_1",
      email: "staff.tax@example.test",
      name: "Alex Tax"
    )
  end
  let!(:grant) do
    TenantScope.as_system(reason: "Seed active Tax staff grant") do
      TaxStaffAccessGrant.create!(
        organization: organization,
        user: user,
        tax_role: "admin",
        tax_user_id: 777,
        status: "active",
        granted_at: Time.current
      )
    end
  end

  let(:clerk_service) { instance_double(ClerkInvitationService) }

  def mint_jwt(sub: user.clerk_id, iss: payroll_issuer, azp: tax_origin, fva: [ 0, 0 ], two_factor_enabled: true, sid: "sess_tax_1", exp: 5.minutes.from_now.to_i, key: rsa_key)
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
    }.compact
    JWT.encode(payload, key, "RS256", { kid: kid })
  end

  def post_verify(token:, origin: tax_origin, secret: shared_secret)
    headers = { "CONTENT_TYPE" => "application/json" }
    headers["X-Shared-Secret"] = secret unless secret.nil?
    body = { token: token }
    body[:origin] = origin unless origin.nil?
    post "/api/v1/internal/tax_staff_access/verify", params: body.to_json, headers: headers
  end

  around do |example|
    saved = ENV.to_h.slice(
      "TAX_STAFF_AUTH_SHARED_SECRET",
      "TAX_STAFF_ALLOWED_ORIGINS",
      "CLERK_ISSUER",
      "CLERK_AUTHORIZED_PARTIES"
    )
    ENV["TAX_STAFF_AUTH_SHARED_SECRET"] = shared_secret
    ENV["TAX_STAFF_ALLOWED_ORIGINS"] = tax_origin
    ENV["CLERK_ISSUER"] = payroll_issuer
    ENV["CLERK_AUTHORIZED_PARTIES"] = "https://payroll.example.test"
    example.run
  ensure
    %w[TAX_STAFF_AUTH_SHARED_SECRET TAX_STAFF_ALLOWED_ORIGINS CLERK_ISSUER CLERK_AUTHORIZED_PARTIES].each do |key|
      ENV[key] = saved[key]
    end
  end

  before do
    allow_any_instance_of(ClerkTokenVerifier).to receive(:fetch_jwks).and_return([ jwk_hash ])
    allow(ClerkInvitationService).to receive(:new).and_return(clerk_service)
  end

  it "authorizes a valid Payroll Clerk JWT with verified MFA and active Tax grant and sets Cache-Control: no-store" do
    post_verify(token: mint_jwt)

    expect(response).to have_http_status(:ok)
    expect(response.headers["Cache-Control"]).to eq("no-store")
    expect(response.parsed_body).to eq(
      "authorized" => true,
      "issuer" => payroll_issuer,
      "clerk_id" => user.clerk_id,
      "payroll_user_id" => user.id,
      "organization_id" => organization.id,
      "grant_id" => grant.id,
      "tax_role" => "admin",
      "tax_user_id" => 777,
      "email" => user.email,
      "name" => user.name,
      "mfa_verified" => true
    )
  end

  it "fails closed when shared secret is missing, too short, or invalid" do
    ENV["TAX_STAFF_AUTH_SHARED_SECRET"] = "too-short"
    post_verify(token: mint_jwt, secret: "too-short")
    expect(response).to have_http_status(:service_unavailable)
    expect(response.headers["Cache-Control"]).to eq("no-store")
    expect(response.parsed_body["code"]).to eq("verification_not_configured")

    ENV["TAX_STAFF_AUTH_SHARED_SECRET"] = shared_secret
    post_verify(token: mint_jwt, secret: nil)
    expect(response).to have_http_status(:unauthorized)
    expect(response.parsed_body["code"]).to eq("invalid_shared_secret")

    post_verify(token: mint_jwt, secret: "x" * 40)
    expect(response).to have_http_status(:unauthorized)
    expect(response.parsed_body["code"]).to eq("invalid_shared_secret")
  end

  it "fails closed when TAX_STAFF_ALLOWED_ORIGINS is unset or empty" do
    ENV["TAX_STAFF_ALLOWED_ORIGINS"] = ""
    post_verify(token: mint_jwt)
    expect(response).to have_http_status(:service_unavailable)
    expect(response.parsed_body["code"]).to eq("allowed_origins_not_configured")
  end

  it "rejects wrong issuer, wrong origin, Payroll client subdomain origin, and azp/origin mismatch" do
    # Wrong issuer
    post_verify(token: mint_jwt(iss: "https://legacy-tax.clerk.accounts.dev"))
    expect(response).to have_http_status(:unauthorized)
    expect(response.parsed_body["code"]).to eq("invalid_token")

    # Wrong signing key
    post_verify(token: mint_jwt(key: other_rsa_key))
    expect(response).to have_http_status(:unauthorized)
    expect(response.parsed_body["code"]).to eq("invalid_token")

    # Missing or blank origin parameter fails closed with 403 origin_required
    post_verify(token: mint_jwt, origin: nil)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("origin_required")

    post_verify(token: mint_jwt, origin: "   ")
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("origin_required")

    # Wrong origin parameter
    post_verify(token: mint_jwt, origin: "https://evil.example.test")
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("origin_not_allowed")

    # Token azp is Payroll console origin (not in TAX_STAFF_ALLOWED_ORIGINS)
    post_verify(token: mint_jwt(azp: "https://payroll.example.test"), origin: tax_origin)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("origin_not_allowed")

    # Token azp allowed, but does not match request origin
    other_tax_origin = "https://tax-staging.example.test"
    ENV["TAX_STAFF_ALLOWED_ORIGINS"] = "#{tax_origin},#{other_tax_origin}"
    post_verify(token: mint_jwt(azp: other_tax_origin), origin: tax_origin)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("origin_not_allowed")

    # Client/employee subdomain origin is never allowed even if placed in env
    client_origin = "https://alpha-tax-test.#{TenantSubdomainRegistry::DEFAULT_ROOT_DOMAIN}"
    ENV["TAX_STAFF_ALLOWED_ORIGINS"] = "#{tax_origin},#{client_origin}"
    post_verify(token: mint_jwt(azp: client_origin), origin: client_origin)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("origin_not_allowed")
  end

  it "rejects missing or unverified MFA with explicit MfaPolicy codes" do
    post_verify(token: mint_jwt(two_factor_enabled: false, fva: [ 0, -1 ]))
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("mfa_enrollment_required")

    post_verify(token: mint_jwt(two_factor_enabled: true, fva: [ 0, -1 ]))
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("mfa_required")
  end

  it "resolves strictly by immutable clerk_id and never falls back to email or pending subjects" do
    post_verify(token: mint_jwt(sub: "user_different_subject_same_email"))
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("payroll_account_unbound")

    post_verify(token: mint_jwt(sub: "pending_abc123"))
    expect(response).to have_http_status(:unauthorized)
    expect(response.parsed_body["code"]).to eq("invalid_identity")
  end

  it "rejects when organization feature gate is off (default)" do
    organization.update!(tax_staff_shared_login_enabled: false)
    post_verify(token: mint_jwt)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("feature_disabled")
  end

  it "rejects portal_employee and accountant users without an active grant with tax_grant_missing and never calls Clerk session lookup" do
    portal_emp = create(
      :user,
      organization: organization,
      company: company,
      role: :portal_employee,
      clerk_id: "user_portal_no_grant",
      deactivated_at: 2.days.ago
    )
    accountant = create(
      :user,
      organization: organization,
      company: company,
      role: :accountant,
      clerk_id: "user_acct_no_grant",
      deactivated_at: 2.days.ago
    )

    expect(clerk_service).not_to receive(:fetch_session)

    [ portal_emp, accountant ].each do |ungranted_user|
      post_verify(token: mint_jwt(sub: ungranted_user.clerk_id, sid: "sess_ungranted_#{ungranted_user.id}"))
      expect(response).to have_http_status(:forbidden), "expected 403 for #{ungranted_user.role}"
      expect(response.parsed_body["code"]).to eq("tax_grant_missing")
    end
  end

  it "rejects when organization is inactive, including for super_admin users" do
    super_admin = create(
      :user,
      organization: organization,
      company: company,
      role: :super_admin,
      clerk_id: "user_super_inactive_org"
    )
    TenantScope.as_system(reason: "Seed grant for super_admin inactive org check") do
      TaxStaffAccessGrant.create!(
        organization: organization,
        user: super_admin,
        tax_role: "admin",
        status: "active",
        granted_at: Time.current
      )
    end
    organization.update!(status: "inactive")

    post_verify(token: mint_jwt)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("account_inactive")

    post_verify(token: mint_jwt(sub: super_admin.clerk_id))
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("account_inactive")
  end

  it "enforces SharedIdentity::SessionFence for reactivated Payroll staff roles (not only tax_only)" do
    staff = create(
      :user,
      organization: organization,
      company: company,
      role: :accountant,
      clerk_id: "user_reactivated_acct"
    )
    TenantScope.as_system(reason: "Seed grant for reactivated accountant") do
      TaxStaffAccessGrant.create!(
        organization: organization,
        user: staff,
        tax_role: "employee",
        status: "active",
        granted_at: Time.current
      )
    end
    staff.update!(active: false)
    staff.update!(active: true)

    old_created_ms = ((staff.reload.deactivated_at - 1.minute).to_r * 1000).floor
    allow(clerk_service).to receive(:fetch_session).with("sess_acct_old").and_return(
      "id" => "sess_acct_old",
      "user_id" => staff.clerk_id,
      "created_at" => old_created_ms
    )

    post_verify(token: mint_jwt(sub: staff.clerk_id, sid: "sess_acct_old"))
    expect(response).to have_http_status(:unauthorized)
    expect(response.parsed_body["code"]).to eq("session_predates_reactivation")
  end

  it "refuses an ineligible role even with a stale active grant, without a Clerk session lookup" do
    expect(clerk_service).not_to receive(:fetch_session)

    %i[time_supervisor portal_employee website_editor].each do |role|
      login = create(:user, organization: organization, company: company, role: role,
        clerk_id: "user_stale_grant_#{role}", deactivated_at: 2.days.ago)
      TenantScope.as_system(reason: "Seed stale grant for #{role}") do
        TaxStaffAccessGrant.create!(
          organization: organization, user: login, tax_role: "employee", status: "active", granted_at: Time.current
        )
      end

      post_verify(token: mint_jwt(sub: login.clerk_id, sid: "sess_stale_#{role}"))
      expect(response).to have_http_status(:forbidden), "expected 403 for #{role}"
      expect(response.parsed_body["code"]).to eq("role_not_eligible")
    end
  end

  it "enforces staging tester bindings when DEPLOYMENT_ENV=staging" do
    saved_env = ENV.to_h.slice("DEPLOYMENT_ENV", "STAGING_TESTER_BINDINGS")
    user.update!(clerk_id: "user_taxverified1")
    ENV["DEPLOYMENT_ENV"] = "staging"
    ENV["STAGING_TESTER_BINDINGS"] = [
      { "user_id" => user.id, "email" => user.email, "clerk_subject" => user.clerk_id }
    ].to_json

    # Bound staging tester succeeds.
    post_verify(token: mint_jwt(sub: user.clerk_id))
    expect(response).to have_http_status(:ok)

    # Non-tester Clerk user fails closed with 403 staging_tester_required.
    other_staff = create(
      :user,
      organization: organization,
      company: company,
      role: :tax_only,
      clerk_id: "user_stagingoutsider1"
    )
    TenantScope.as_system(reason: "Grant for staging non-tester check") do
      TaxStaffAccessGrant.create!(
        organization: organization,
        user: other_staff,
        tax_role: "employee",
        status: "active",
        granted_at: Time.current
      )
    end
    post_verify(token: mint_jwt(sub: other_staff.clerk_id))
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("staging_tester_required")

    # Mismatched user_id/email binding fails closed with 403 staging_tester_required.
    ENV["STAGING_TESTER_BINDINGS"] = [
      { "user_id" => user.id + 999, "email" => user.email, "clerk_subject" => user.clerk_id }
    ].to_json
    post_verify(token: mint_jwt(sub: user.clerk_id))
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("staging_tester_required")

    # Missing/invalid STAGING_TESTER_BINDINGS fails closed with 403 staging_tester_required.
    ENV["STAGING_TESTER_BINDINGS"] = ""
    post_verify(token: mint_jwt(sub: user.clerk_id))
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("staging_tester_required")
  ensure
    %w[DEPLOYMENT_ENV STAGING_TESTER_BINDINGS].each { |k| ENV[k] = saved_env[k] }
  end

  it "preserves Cache-Control: no-store and logs only exception class on unexpected errors" do
    allow_any_instance_of(TaxStaffAccess::Verifier).to receive(:call).and_raise(RuntimeError, "sensitive-token-leak-test")
    expect(Rails.logger).to receive(:error).with("[TaxStaffAccessController] Verification failed unexpectedly: RuntimeError")

    post_verify(token: mint_jwt)

    expect(response).to have_http_status(:service_unavailable)
    expect(response.headers["Cache-Control"]).to eq("no-store")
    expect(response.parsed_body).to include("authorized" => false, "code" => "verification_unavailable")
    expect(response.body).not_to include("sensitive-token-leak-test")
  end

  it "takes effect on the next request when grant is revoked or shared identity is deactivated/reactivated" do
    token = mint_jwt(sid: "sess_open_1")

    post_verify(token: token)
    expect(response).to have_http_status(:ok)

    # Revoke grant during open Clerk session -> immediately refused.
    TenantScope.as_system(reason: "Revoke grant mid-session") do
      grant.update!(status: "revoked", revoked_at: Time.current, revocation_reason: "Immediate revoke")
    end
    post_verify(token: token)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("tax_grant_revoked")

    # Re-grant, then deactivate user -> immediately refused.
    TenantScope.as_system(reason: "Re-grant for deactivation test") do
      TaxStaffAccessGrant.create!(
        organization: organization,
        user: user,
        tax_role: "admin",
        status: "active",
        granted_at: Time.current
      )
    end
    user.update!(active: false)
    post_verify(token: token)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("account_inactive")

    # Reactivate user, but old session predates deactivation -> refused by generalized session fence.
    user.update!(active: true)
    old_created_ms = ((user.reload.deactivated_at - 1.minute).to_r * 1000).floor
    allow(clerk_service).to receive(:fetch_session).with("sess_open_1").and_return(
      "id" => "sess_open_1",
      "user_id" => user.clerk_id,
      "created_at" => old_created_ms
    )
    post_verify(token: token)
    expect(response).to have_http_status(:unauthorized)
    expect(response.parsed_body["code"]).to eq("session_predates_reactivation")

    # New session created after deactivation + skew allowance succeeds.
    fresh_created_ms = ((user.deactivated_at + SharedIdentity::SessionFence::SESSION_SKEW_ALLOWANCE + 10.seconds).to_r * 1000).floor
    allow(clerk_service).to receive(:fetch_session).with("sess_fresh_2").and_return(
      "id" => "sess_fresh_2",
      "user_id" => user.clerk_id,
      "created_at" => fresh_created_ms
    )
    post_verify(token: mint_jwt(sid: "sess_fresh_2"))
    expect(response).to have_http_status(:ok)
  end

  it "refuses a session fenced by W4AssistedSigning" do
    allow(W4AssistedSigning).to receive(:facilitator_session_fenced?).and_return(true)

    post_verify(token: mint_jwt)
    expect(response).to have_http_status(:unauthorized)
    expect(response.parsed_body["code"]).to eq("session_revoked")
  end

  it "is excluded from the employee_web route allowlist" do
    expect(ProcessRole::EMPLOYEE_WEB_ROUTE_PATTERN).not_to match("/api/v1/internal/tax_staff_access/verify")
    expect(ProcessRole::EMPLOYEE_WEB_ROUTE_PATTERN).not_to match("/api/v1/admin/tax_staff_access_grants")
  end
end
