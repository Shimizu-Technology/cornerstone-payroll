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

    # Wrong origin parameter
    post_verify(token: mint_jwt, origin: "https://evil.example.test")
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("origin_not_allowed")

    # Token azp is Payroll console origin (not in TAX_STAFF_ALLOWED_ORIGINS)
    post_verify(token: mint_jwt(azp: "https://payroll.example.test"), origin: nil)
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

  it "is not mounted when APP_PROCESS_ROLE=employee_web" do
    routes = ActionDispatch::Routing::RouteSet.new
    saved_role = ENV["APP_PROCESS_ROLE"]
    ENV["APP_PROCESS_ROLE"] = ProcessRole::EMPLOYEE_WEB
    routes.draw { instance_eval(File.read(Rails.root.join("config/routes.rb"))) }

    paths = routes.routes.map { |r| r.path.spec.to_s }
    expect(paths.none? { |p| p.include?("internal/tax_staff_access") }).to be(true)
    expect(paths.none? { |p| p.include?("admin/tax_staff_access_grants") }).to be(true)
  ensure
    ENV["APP_PROCESS_ROLE"] = saved_role
  end
end
