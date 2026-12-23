# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Tax Client Portal auth, cross-org links, MFA-gated redemption, and /auth/me switcher", type: :request do
  let(:base_domain) { "portal-base.example.test" }
  let(:issuer) { "https://clerk.example.test" }
  let(:payroll_origin) { "https://payroll.example.test" }
  let(:org_a_portal_origin) { "https://harbor-tax.portal.#{base_domain}" }
  let(:org_b_portal_origin) { "https://coral-tax.portal.#{base_domain}" }
  let(:signing_key) { OpenSSL::PKey::RSA.generate(2048) }
  let(:jwk) { JWT::JWK.new(signing_key) }
  let(:jwks_fetch) { ->(_uri) { [ 200, { "keys" => [ jwk.export.deep_stringify_keys ] } ] } }

  let!(:org_a) { create(:organization, name: "Harbor Tax Services", portal_host_label: "harbor-tax") }
  let!(:org_b) { create(:organization, name: "Coral Tax Advisory", portal_host_label: "coral-tax") }
  let!(:company_a) { create(:company, organization: org_a, name: "Harbor Employer Co") }
  let!(:company_b) { create(:company, organization: org_b, name: "Coral Employer Co") }
  let!(:admin_a) { create(:user, organization: org_a, company: company_a, role: :org_admin, clerk_id: "user_p302_admin_a") }
  let!(:admin_b) { create(:user, organization: org_b, company: company_b, role: :org_admin, clerk_id: "user_p302_admin_b") }
  let!(:dual_payroll_user) do
    create(
      :user,
      organization: org_a,
      company: company_a,
      role: :client,
      name: "Synthetic Dual Client",
      email: "dual.client.p302@example.test",
      clerk_id: "user_p302_dual_client"
    )
  end

  around do |example|
    previous_domain = ENV["TAX_PORTAL_BASE_DOMAIN"]
    previous_mfa = ENV["REQUIRE_MFA"]
    previous_clerk_key = ENV["CLERK_SECRET_KEY"]
    ENV["TAX_PORTAL_BASE_DOMAIN"] = base_domain
    ENV["REQUIRE_MFA"] = "false"
    ENV["CLERK_SECRET_KEY"] = nil
    TaxPortalOriginRegistry.invalidate!
    RlsDatabase.reset_isolated_runtime_cache!
    example.run
  ensure
    ENV["TAX_PORTAL_BASE_DOMAIN"] = previous_domain
    ENV["REQUIRE_MFA"] = previous_mfa
    ENV["CLERK_SECRET_KEY"] = previous_clerk_key
    TaxPortalOriginRegistry.invalidate!
    RlsDatabase.reset_isolated_runtime_cache!
  end

  before do
    create(:company_assignment, user: dual_payroll_user, company: company_a)
    stub_clerk_verifier!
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

  def activate_portal!(org, actor)
    TenantScope.as_system(reason: "Activate client portal switch in p3.02 spec") do
      OrganizationModuleSwitch.create!(
        organization: org,
        key: OrganizationModuleSwitch::TAX_PRACTICE_CLIENT_PORTAL_KEY,
        turned_on_at: Time.current,
        turned_on_by: actor
      )
    end
    TaxPortalOriginRegistry.invalidate!
  end

  def create_tax_client!(org, first_name:, last_name: "Taxpayer")
    TenantScope.with_tax_staff(org.id) do
      TaxClient.create!(
        organization: org,
        first_name: first_name,
        last_name: last_name,
        email: "#{first_name.downcase}.#{SecureRandom.hex(3)}@example.test"
      )
    end
  end

  def create_disclosure_consent!(org, client, actor)
    stage = TenantScope.with_tax_staff(org.id) do
      TaxWorkflowStage.find_by(organization: org) ||
        TaxWorkflowStage.create!(organization: org, name: "Intake", slug: "intake", position: 1)
    end
    tax_return = TenantScope.with_tax_staff(org.id) do
      TaxReturn.create!(
        organization: org,
        tax_client: client,
        tax_year: 2026,
        return_type: "individual",
        form_type: "1040",
        jurisdiction: "guam",
        stage: stage
      )
    end
    doc = clean_tax_document!(tax_return)
    tax_consent!(
      client,
      doc,
      purpose: "portal_third_party_access",
      recipient_name: "Authorized Representative",
      created_by: actor
    )
  end

  def create_active_link!(org:, client:, user:, relationship: "self", authorization_basis: nil, consent: nil)
    TenantScope.with_tax_staff(org.id) do
      TaxClientAccountLink.create!(
        organization: org,
        tax_client: client,
        user: user,
        relationship: relationship,
        authorization_basis: authorization_basis,
        tax_return_consent: consent,
        status: "active",
        accepted_at: Time.current
      )
    end
  end

  def create_invite!(org:, client:, relationship: "self", authorization_basis: nil, consent: nil,
                     invited_email: "new.taxpayer@example.test", expires_at: 7.days.from_now)
    raw_token, digest = TaxClientAccountLink.generate_invite_token
    link = TenantScope.with_tax_staff(org.id) do
      TaxClientAccountLink.create!(
        organization: org,
        tax_client: client,
        relationship: relationship,
        authorization_basis: authorization_basis,
        tax_return_consent: consent,
        status: "invited",
        invite_token_digest: digest,
        invite_expires_at: expires_at,
        invited_by: (org == org_a ? admin_a : admin_b),
        invited_email: invited_email
      )
    end
    [ link, raw_token ]
  end

  def jwt_headers(sub:, azp: org_b_portal_origin, fva: [ 0, 0 ], two_factor_enabled: true, sid: "sess_p302_ok", extra_claims: {}, extra_headers: {})
    claims = {
      sub: sub,
      iss: issuer,
      azp: azp,
      exp: 5.minutes.from_now.to_i,
      iat: Time.current.to_i,
      sid: sid,
      fva: fva,
      two_factor_enabled: two_factor_enabled
    }.merge(extra_claims)
    token = JWT.encode(claims, signing_key, "RS256", kid: jwk.kid)
    {
      "Authorization" => "Bearer #{token}",
      "Origin" => azp,
      "REMOTE_ADDR" => "192.0.2.99",
      "User-Agent" => "p3.02 spec"
    }.merge(extra_headers)
  end

  def read_tax_audit_logs(org_id = nil)
    TenantScope.as_tax_system(reason: "Inspect tax_audit_logs in p3.02 spec", actor: "rspec") do
      scope = TaxAuditLog.order(:id)
      org_id ? scope.where(organization_id: org_id).to_a : scope.to_a
    end
  end

  describe "MFA-before-bind invite redemption (POST /api/v1/tax_portal/invitations/redeem)" do
    before do
      activate_portal!(org_a, admin_a)
      activate_portal!(org_b, admin_b)
    end

    it "refuses redemption without MFA BEFORE creating a standalone tax_client user or binding the invite, then redeems single-use once MFA is verified" do
      client_b = create_tax_client!(org_b, first_name: "FirstTime")
      invite, raw_token = create_invite!(org: org_b, client: client_b, invited_email: "firsttime.taxpayer@example.test")

      # Missing second factor (REQUIRE_MFA=false!) -> 403 mfa_required, zero User created, invite stays untouched!
      expect {
        expect {
          post "/api/v1/tax_portal/invitations/redeem",
            params: { token: raw_token },
            headers: jwt_headers(
              sub: "user_p302_brand_new",
              azp: org_b_portal_origin,
              fva: [ 0, -1 ],
              two_factor_enabled: true,
              extra_claims: { email: "firsttime.taxpayer@example.test", name: "First Time Taxpayer" }
            )
        }.not_to change(User, :count)
      }.not_to change(AuditLog, :count)

      expect(response).to have_http_status(:forbidden)
      expect(response.headers["Cache-Control"]).to eq("private, no-store")
      expect(response.parsed_body["code"]).to eq("mfa_required")

      reloaded_invite = TenantScope.with_tax_staff(org_b.id) { invite.reload }
      expect(reloaded_invite.status).to eq("invited")
      expect(reloaded_invite.user_id).to be_nil
      expect(reloaded_invite.invite_token_digest).to be_present

      # Now with verified second factor -> creates standalone tax_client user (company_id: nil), activates link, clears token!
      expect {
        post "/api/v1/tax_portal/invitations/redeem",
          params: { token: raw_token },
          headers: jwt_headers(
            sub: "user_p302_brand_new",
            azp: org_b_portal_origin,
            fva: [ 0, 0 ],
            two_factor_enabled: true,
            extra_claims: { email: "firsttime.taxpayer@example.test", name: "First Time Taxpayer" }
          )
      }.to change(User, :count).by(1)

      expect(response).to have_http_status(:ok), response.body
      expect(response.headers["Cache-Control"]).to eq("private, no-store")
      body = response.parsed_body
      expect(body.dig("user", "role")).to eq("tax_client")
      expect(body.dig("link", "id")).to eq(invite.id)
      expect(body.dig("link", "portal_url")).to eq(org_b_portal_origin)

      created_user = User.find_by!(clerk_id: "user_p302_brand_new")
      expect(created_user.role).to eq("tax_client")
      expect(created_user.company_id).to be_nil
      expect(created_user.organization_id).to eq(org_b.id)

      reloaded_invite = TenantScope.with_tax_staff(org_b.id) { invite.reload }
      expect(reloaded_invite.status).to eq("active")
      expect(reloaded_invite.user_id).to eq(created_user.id)
      expect(reloaded_invite.invite_token_digest).to be_nil
      expect(reloaded_invite.invite_expires_at).to be_nil

      # Single-use: replaying the same token returns uniform 404!
      post "/api/v1/tax_portal/invitations/redeem",
        params: { token: raw_token },
        headers: jwt_headers(sub: "user_p302_brand_new", azp: org_b_portal_origin)
      expect(response).to have_http_status(:not_found)

      logs = read_tax_audit_logs(org_b.id)
      expect(logs.any? { |log| log.action == "authentication#mfa_required_denied" && log.outcome == "denied" }).to be(true)
      expect(logs.any? { |log| log.action == "tax_portal_invitations#redeem" && log.outcome == "success" && log.actor_user_id == created_user.id }).to be(true)
    end

    it "refuses non-self invite redemption when authorization_basis is missing and requires active §7216 consent when basis is sec_7216_disclosure_consent" do
      client_b = create_tax_client!(org_b, first_name: "SpouseTarget")
      invite_missing_basis, token_missing = create_invite!(org: org_b, client: client_b, relationship: "spouse", authorization_basis: nil)

      expect {
        post "/api/v1/tax_portal/invitations/redeem",
          params: { token: token_missing },
          headers: jwt_headers(sub: "user_p302_spouse_unbound", azp: org_b_portal_origin,
            extra_claims: { email: "spouse.unbound@example.test" })
      }.not_to change(User, :count)

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["code"]).to eq("authorization_basis_required")
      expect(TenantScope.with_tax_staff(org_b.id) { invite_missing_basis.reload.status }).to eq("invited")

      # With sec_7216_disclosure_consent + active consent -> activates cleanly; revoking consent immediately yields 404.
      consent = create_disclosure_consent!(org_b, client_b, admin_b)
      invite_consented, token_consented = create_invite!(
        org: org_b,
        client: client_b,
        relationship: "authorized_representative",
        authorization_basis: "sec_7216_disclosure_consent",
        consent: consent,
        invited_email: dual_payroll_user.email
      )

      post "/api/v1/tax_portal/invitations/redeem",
        params: { token: token_consented },
        headers: jwt_headers(sub: dual_payroll_user.clerk_id, azp: org_b_portal_origin)
      expect(response).to have_http_status(:ok), response.body

      get "/api/v1/tax_portal/context",
        headers: jwt_headers(sub: dual_payroll_user.clerk_id, azp: org_b_portal_origin,
          extra_headers: { "X-Tax-Portal-Link-Id" => invite_consented.id.to_s })
      expect(response).to have_http_status(:ok)

      TenantScope.with_tax_staff(org_b.id) do
        consent.revoke!(actor: admin_b, reason: "Consent revoked")
      end

      get "/api/v1/tax_portal/context",
        headers: jwt_headers(sub: dual_payroll_user.clerk_id, azp: org_b_portal_origin,
          extra_headers: { "X-Tax-Portal-Link-Id" => invite_consented.id.to_s })
      expect(response).to have_http_status(:not_found)
    end

    it "never auto-links by email when an unbound Clerk account presents an existing user's email" do
      client_b = create_tax_client!(org_b, first_name: "Collision")
      invite, raw_token = create_invite!(org: org_b, client: client_b, invited_email: dual_payroll_user.email)

      expect {
        post "/api/v1/tax_portal/invitations/redeem",
          params: { token: raw_token },
          headers: jwt_headers(
            sub: "user_p302_different_clerk_sub",
            azp: org_b_portal_origin,
            extra_claims: { email: dual_payroll_user.email }
          )
      }.not_to change(User, :count)

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("email_already_in_use")
      expect(dual_payroll_user.reload.clerk_id).to eq("user_p302_dual_client")
      expect(TenantScope.with_tax_staff(org_b.id) { invite.reload.status }).to eq("invited")
    end

    it "refuses invite redemption for mismatched email, wrong portal host, Payroll-origin token, expired invite, and archived client" do
      client_b = create_tax_client!(org_b, first_name: "GuardChecks")
      invite, raw_token = create_invite!(org: org_b, client: client_b, invited_email: "expected.recipient@example.test")

      # Mismatched signed-in email is refused without creating a user or consuming the invite.
      expect {
        post "/api/v1/tax_portal/invitations/redeem",
          params: { token: raw_token },
          headers: jwt_headers(
            sub: "user_p302_wrong_email",
            azp: org_b_portal_origin,
            extra_claims: { email: "someone.else@example.test" }
          )
      }.not_to change(User, :count)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("invite_email_mismatch")
      expect(TenantScope.with_tax_staff(org_b.id) { invite.reload.status }).to eq("invited")

      # Org B invite redeemed on Org A portal host returns uniform 404.
      post "/api/v1/tax_portal/invitations/redeem",
        params: { token: raw_token },
        headers: jwt_headers(
          sub: "user_p302_wrong_host",
          azp: org_a_portal_origin,
          extra_claims: { email: "expected.recipient@example.test" }
        )
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body).to eq({ "error" => "Not found" })

      # Payroll-origin token is refused on redeem when TAX_PORTAL_BASE_DOMAIN is configured.
      post "/api/v1/tax_portal/invitations/redeem",
        params: { token: raw_token },
        headers: jwt_headers(
          sub: "user_p302_payroll_origin",
          azp: payroll_origin,
          extra_claims: { email: "expected.recipient@example.test" }
        )
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("tax_portal_origin_required")

      # Expired invite returns uniform 404.
      _expired_invite, expired_token = create_invite!(
        org: org_b,
        client: client_b,
        invited_email: "expired.recipient@example.test",
        expires_at: 1.minute.ago
      )
      post "/api/v1/tax_portal/invitations/redeem",
        params: { token: expired_token },
        headers: jwt_headers(
          sub: "user_p302_expired",
          azp: org_b_portal_origin,
          extra_claims: { email: "expired.recipient@example.test" }
        )
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body).to eq({ "error" => "Not found" })

      # Archived tax client invite returns uniform 404.
      TenantScope.with_tax_staff(org_b.id) do
        client_b.update!(archived_at: Time.current, archived_by: admin_b)
      end
      post "/api/v1/tax_portal/invitations/redeem",
        params: { token: raw_token },
        headers: jwt_headers(
          sub: "user_p302_archived",
          azp: org_b_portal_origin,
          extra_claims: { email: "expected.recipient@example.test" }
        )
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body).to eq({ "error" => "Not found" })
    end

    it "tells the holder of a replaced link it was replaced, on its own portal host only, until the newer one is accepted" do
      client_b = create_tax_client!(org_b, first_name: "Replaced")
      email = client_b.email
      issue = lambda do |replace|
        TenantScope.with_tax_staff(org_b.id) do
          TaxPortal::StaffPortalAccessService.new(organization: org_b, tax_client: client_b, actor: admin_b)
            .invite({ relationship: "self", invited_email: email }, replace: replace)
        end
      end
      redeem = lambda do |token, azp: org_b_portal_origin, sub: "user_p302_replaced"|
        post "/api/v1/tax_portal/invitations/redeem", params: { token: token },
          headers: jwt_headers(sub: sub, azp: azp, extra_claims: { email: email, name: "Replaced Taxpayer" })
      end

      first = issue.call(nil)
      # A resend reissues the same link with a new token.
      second = issue.call(:any)
      expect(second.link.id).to eq(first.link.id)

      redeem.call(first.raw_token)
      expect(response).to have_http_status(:not_found)
      expect(response.headers["Cache-Control"]).to eq("private, no-store")
      expect(response.parsed_body).to eq("error" => "This invitation was replaced by a newer one", "code" => "portal_invite_replaced")
      denied = read_tax_audit_logs(org_b.id).select { |log| log.action == "tax_portal_invitations#redeem" && log.outcome == "denied" }
      expect(denied.last.metadata).to include("code" => "portal_invite_replaced")
      expect(denied.last.reason).to eq("Invite token was replaced by a newer invitation")
      expect(TenantScope.with_tax_staff(org_b.id) { first.link.reload.status }).to eq("invited")

      # Another firm's portal host learns nothing.
      redeem.call(first.raw_token, azp: org_a_portal_origin)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body).to eq({ "error" => "Not found" })

      # A token that never existed reads as any other dead link.
      redeem.call(SecureRandom.urlsafe_base64(32))
      expect(response.parsed_body).to eq({ "error" => "Not found" })

      redeem.call(second.raw_token)
      expect(response).to have_http_status(:ok), response.body
      expect(TenantScope.with_tax_staff(org_b.id) { first.link.reload.replaced_invite_token_digest }).to be_nil

      # Once the newer invitation is accepted, the old link reads as used.
      redeem.call(first.raw_token)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body).to eq({ "error" => "Not found" })
    end

    describe "a replaced invitation link" do
      let(:client_b) { create_tax_client!(org_b, first_name: "Chain") }

      def issue!(replace)
        TenantScope.with_tax_staff(org_b.id) do
          TaxPortal::StaffPortalAccessService.new(organization: org_b, tax_client: client_b, actor: admin_b)
            .invite({ relationship: "self", invited_email: client_b.email }, replace: replace)
        end
      end

      def redeem!(token, sub: "user_p302_chain")
        post "/api/v1/tax_portal/invitations/redeem", params: { token: token },
          headers: jwt_headers(sub: sub, azp: org_b_portal_origin, extra_claims: { email: client_b.email, name: "Chain Taxpayer" })
      end

      def expect_replaced
        expect(response).to have_http_status(:not_found)
        expect(response.parsed_body["code"]).to eq("portal_invite_replaced")
      end

      def expect_generic
        expect(response).to have_http_status(:not_found)
        expect(response.parsed_body).to eq({ "error" => "Not found" })
      end

      it "says replaced for each expired invitation a new one replaced, then used for both once the new one is accepted" do
        older, older_token = create_invite!(org: org_b, client: client_b, invited_email: client_b.email, expires_at: 2.days.ago)
        newer, newer_token = create_invite!(org: org_b, client: client_b, invited_email: client_b.email, expires_at: 1.day.ago)
        fresh = issue!(:expired)
        expect(fresh.link.id).to eq(older.id)
        revoked = TenantScope.with_tax_staff(org_b.id) { newer.reload }
        expect(revoked).to have_attributes(status: "revoked", revocation_reason: "Replaced by a new invitation")
        expect(revoked.replaced_invite_token_digest).to eq(TaxClientAccountLink.digest_token(newer_token))

        [ older_token, newer_token ].each do |token|
          redeem!(token)
          expect_replaced
        end

        redeem!(fresh.raw_token)
        expect(response).to have_http_status(:ok), response.body
        markers = TenantScope.with_tax_staff(org_b.id) do
          TaxClientAccountLink.where(tax_client_id: client_b.id).pluck(:replaced_invite_token_digest)
        end
        expect(markers).to all(be_nil)
        [ older_token, newer_token ].each do |token|
          redeem!(token)
          expect_generic
        end
      end

      it "leaves another client's replaced link alone when this client accepts" do
        other_client = create_tax_client!(org_b, first_name: "Neighbor")
        _neighbor, neighbor_token = create_invite!(org: org_b, client: other_client, invited_email: other_client.email)
        TenantScope.with_tax_staff(org_b.id) do
          TaxPortal::StaffPortalAccessService.new(organization: org_b, tax_client: other_client, actor: admin_b)
            .invite({ relationship: "self", invited_email: other_client.email }, replace: :any)
        end
        first = issue!(nil)
        second = issue!(:any)
        redeem!(second.raw_token)
        expect(response).to have_http_status(:ok), response.body
        redeem!(first.raw_token)
        expect_generic

        post "/api/v1/tax_portal/invitations/redeem", params: { token: neighbor_token },
          headers: jwt_headers(sub: "user_p302_neighbor", azp: org_b_portal_origin, extra_claims: { email: other_client.email })
        expect_replaced
      end

      it "gives the generic denial once staff cancel the newer invitation" do
        first = issue!(nil)
        second = issue!(:any)
        redeem!(first.raw_token)
        expect_replaced

        TenantScope.with_tax_staff(org_b.id) { second.link.reload.revoke!(actor: admin_b, reason: "Sent by mistake") }
        expect(TenantScope.with_tax_staff(org_b.id) { second.link.reload.replaced_invite_token_digest }).to be_nil
        redeem!(first.raw_token)
        expect_generic
      end

      it "gives the generic denial once the newer invitation has expired" do
        first = issue!(nil)
        second = issue!(:any)
        TenantScope.with_tax_staff(org_b.id) { second.link.reload.update!(invite_expires_at: 1.minute.ago) }
        redeem!(first.raw_token)
        expect_generic
      end

      it "gives the generic denial once the client is archived" do
        first = issue!(nil)
        issue!(:any)
        TenantScope.with_tax_staff(org_b.id) { client_b.update!(archived_at: Time.current, archived_by: admin_b) }
        redeem!(first.raw_token)
        expect_generic
      end

      it "says replaced when a resend commits between the lookup and the locked check" do
        first = issue!(nil)
        resent = nil
        allow(TaxClientAccountLink).to receive(:lookup_invite_by_digest).and_wrap_original do |original, digest|
          found = original.call(digest)
          resent ||= issue!(:any)
          found
        end
        redeem!(first.raw_token)
        expect(resent).to be_present
        expect_replaced
        expect(TenantScope.with_tax_staff(org_b.id) { first.link.reload.status }).to eq("invited")
      end
    end

    it "returns 503 identity_service_unavailable on Clerk lookup failure and fails closed without an email claim" do
      client_b = create_tax_client!(org_b, first_name: "LookupFail")
      invite, raw_token = create_invite!(org: org_b, client: client_b, invited_email: "lookup.fail@example.test")

      # Missing email claim outside production fails closed instead of trusting link.invited_email.
      post "/api/v1/tax_portal/invitations/redeem",
        params: { token: raw_token },
        headers: jwt_headers(sub: "user_p302_no_email_claim", azp: org_b_portal_origin)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["code"]).to eq("verified_email_required")

      # Clerk API lookup failure returns retryable 503 identity_service_unavailable.
      clerk_stub = instance_double(ClerkInvitationService, configured?: true, fetch_user: nil)
      allow(ClerkInvitationService).to receive(:new).and_return(clerk_stub)
      post "/api/v1/tax_portal/invitations/redeem",
        params: { token: raw_token },
        headers: jwt_headers(sub: "user_p302_clerk_down", azp: org_b_portal_origin)
      expect(response).to have_http_status(:service_unavailable)
      expect(response.parsed_body["code"]).to eq("identity_service_unavailable")
      expect(TenantScope.with_tax_staff(org_b.id) { invite.reload.status }).to eq("invited")
    end
  end

  describe "TaxPortal::BaseController §1.5 security matrix & cross-org independence" do
    let!(:client_b1) { create_tax_client!(org_b, first_name: "CrossOrgOne") }
    let!(:client_b2) { create_tax_client!(org_b, first_name: "CrossOrgTwo") }
    let!(:link_b1) { create_active_link!(org: org_b, client: client_b1, user: dual_payroll_user, relationship: "self") }
    let!(:link_b2) do
      create_active_link!(
        org: org_b,
        client: client_b2,
        user: dual_payroll_user,
        relationship: "business_owner",
        authorization_basis: "entity_officer"
      )
    end

    before do
      activate_portal!(org_a, admin_a)
      activate_portal!(org_b, admin_b)
    end

    it "allows a cross-org dual-role user to access Portal context, profiles, and /auth/me even when their separate Payroll org is INACTIVE" do
      org_a.update!(status: "inactive")
      expect(dual_payroll_user.reload.payroll_access_allowed?).to be(false)

      get "/api/v1/tax_portal/context",
        headers: jwt_headers(sub: dual_payroll_user.clerk_id, azp: org_b_portal_origin)
      expect(response).to have_http_status(:ok), response.body
      expect(response.headers["Cache-Control"]).to eq("private, no-store")
      expect(response.parsed_body.dig("active_link", "id")).to eq(link_b1.id)
      expect(response.parsed_body.fetch("links").pluck("id")).to eq([ link_b1.id, link_b2.id ])

      # Switch active profile via X-Tax-Portal-Link-Id header.
      get "/api/v1/tax_portal/profiles",
        headers: jwt_headers(sub: dual_payroll_user.clerk_id, azp: org_b_portal_origin,
          extra_headers: { "X-Tax-Portal-Link-Id" => link_b2.id.to_s })
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body["active_link_id"]).to eq(link_b2.id)
      expect(response.parsed_body.fetch("profiles").pluck("id")).to eq([ link_b1.id, link_b2.id ])

      # /api/v1/auth/me stays reachable for the dual-role user with inactive Payroll org!
      get "/api/v1/auth/me",
        headers: jwt_headers(sub: dual_payroll_user.clerk_id, azp: org_b_portal_origin)
      expect(response).to have_http_status(:ok), response.body
      body = response.parsed_body
      expect(body.dig("roles", "tax_client_links_count")).to eq(2)
      expect(body.dig("roles", "client")).to be(false)
      expect(body.dig("user", "company_id")).to be_nil
      expect(body.fetch("tax_portal_workspaces")).to eq([
        {
          "organization_id" => org_b.id,
          "organization_name" => "Coral Tax Advisory",
          "portal_host_label" => "coral-tax",
          "portal_url" => org_b_portal_origin,
          "links_count" => 2
        }
      ])

      # Revoking link_b2 immediately returns uniform 404 on the very next request.
      TenantScope.with_tax_staff(org_b.id) { link_b2.revoke!(actor: admin_b, reason: "Access ended") }
      get "/api/v1/tax_portal/context",
        headers: jwt_headers(sub: dual_payroll_user.clerk_id, azp: org_b_portal_origin,
          extra_headers: { "X-Tax-Portal-Link-Id" => link_b2.id.to_s })
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body).to eq({ "error" => "Not found" })
    end

    it "fails closed with 503 when RlsDatabase.verify_isolated_runtime! raises" do
      allow(RlsDatabase).to receive(:verify_isolated_runtime!)
        .and_raise(RlsDatabase::IsolatedRuntimeNotReadyError, "runtime role not ready")

      get "/api/v1/tax_portal/context",
        headers: jwt_headers(sub: dual_payroll_user.clerk_id, azp: org_b_portal_origin)
      expect(response).to have_http_status(:service_unavailable)
      expect(response.headers["Cache-Control"]).to eq("private, no-store")
      expect(response.parsed_body["code"]).to eq("tax_isolation_unavailable")
    end

    it "unconditionally refuses View-As, Clerk impersonation (act), employee-portal tokens, pending_ sub, and never calls PayrollInvitation" do
      expect(PayrollInvitation).not_to receive(:new)

      # View-As header refused unconditionally with 403 tax_view_as_prohibited.
      get "/api/v1/tax_portal/context",
        headers: jwt_headers(sub: dual_payroll_user.clerk_id, azp: org_b_portal_origin,
          extra_headers: { ViewAsGrant::HEADER => "grant-token" })
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("tax_view_as_prohibited")

      # Clerk act impersonation refused unconditionally.
      get "/api/v1/tax_portal/context",
        headers: jwt_headers(sub: dual_payroll_user.clerk_id, azp: org_b_portal_origin,
          extra_claims: { act: { sub: "user_impersonator" } })
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("tax_view_as_prohibited")

      # pending_ sub refused with 401.
      get "/api/v1/tax_portal/context",
        headers: jwt_headers(sub: "pending_portal_user", azp: org_b_portal_origin)
      expect(response).to have_http_status(:unauthorized)

      # Employee-portal subdomain azp refused with 403.
      employee_origin = "https://harbor-emp.employee.example.test"
      allow(TenantSubdomainRegistry).to receive(:client_origin?).with(employee_origin).and_return(true)
      allow_any_instance_of(ClerkTokenVerifier).to receive(:verify).and_return(
        "sub" => dual_payroll_user.clerk_id,
        "azp" => employee_origin,
        "fva" => [ 0, 0 ],
        "two_factor_enabled" => true
      )
      get "/api/v1/tax_portal/context",
        headers: { "Authorization" => "Bearer synthetic-employee-token", "Origin" => employee_origin }
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("employee_portal_origin_forbidden")
    end

    it "enforces StagingOutboundPolicy, WriteMaintenance, SharedIdentity::SessionFence, and W4AssistedSigning facilitator fence" do
      # StagingOutboundPolicy refuses unbound/unnamed tester.
      allow(StagingOutboundPolicy).to receive(:staging?).and_return(true)
      allow(StagingOutboundPolicy).to receive(:bindings).and_return({ "other@example.test" => "user_other" })
      get "/api/v1/tax_portal/context",
        headers: jwt_headers(sub: dual_payroll_user.clerk_id, azp: org_b_portal_origin)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("staging_access_restricted")
      allow(StagingOutboundPolicy).to receive(:staging?).and_call_original
      allow(StagingOutboundPolicy).to receive(:bindings).and_call_original

      # WriteMaintenance refuses mutating portal endpoints AND unbound sign-ins with 503 + Retry-After.
      allow(WriteMaintenance).to receive(:enabled?).and_return(true)
      post "/api/v1/tax_portal/invitations/redeem",
        params: { token: "a" * 64 },
        headers: jwt_headers(sub: dual_payroll_user.clerk_id, azp: org_b_portal_origin)
      expect(response).to have_http_status(:service_unavailable)
      expect(response.headers["Retry-After"]).to be_present

      get "/api/v1/tax_portal/context",
        headers: jwt_headers(sub: "user_p302_unbound_maint", azp: org_b_portal_origin)
      expect(response).to have_http_status(:service_unavailable)
      expect(response.headers["Retry-After"]).to be_present
      expect(response.headers["Cache-Control"]).to eq("private, no-store")
      allow(WriteMaintenance).to receive(:enabled?).and_call_original

      # SharedIdentity::SessionFence enforced unconditionally on portal sessions (even for client role!).
      dual_payroll_user.update_columns(deactivated_at: Time.current)
      allow(SharedIdentity::SessionFence).to receive(:session_created_at).and_return(10.minutes.ago)
      get "/api/v1/tax_portal/context",
        headers: jwt_headers(sub: dual_payroll_user.clerk_id, azp: org_b_portal_origin)
      expect(response).to have_http_status(:unauthorized)
      expect(response.parsed_body["code"]).to eq("session_predates_reactivation")
      dual_payroll_user.update_columns(deactivated_at: nil)

      # W4AssistedSigning facilitator fence enforced.
      allow(W4AssistedSigning).to receive(:facilitator_session_fenced?).and_return(true)
      get "/api/v1/tax_portal/context",
        headers: jwt_headers(sub: dual_payroll_user.clerk_id, azp: org_b_portal_origin)
      expect(response).to have_http_status(:unauthorized)
      expect(response.parsed_body["code"]).to eq("session_revoked")
    end

    it "returns uniform 404 when org.tax_practice.client_portal is switched off or user has no link" do
      # Unlinked user gets uniform 404.
      get "/api/v1/tax_portal/context",
        headers: jwt_headers(sub: admin_a.clerk_id, azp: org_b_portal_origin)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body).to eq({ "error" => "Not found" })

      # Switch off org B's client portal -> uniform 404 even with payroll_origin JWT.
      TenantScope.as_system(reason: "Switch off client portal in p3.02 spec") do
        OrganizationModuleSwitch.where(
          organization: org_b,
          key: OrganizationModuleSwitch::TAX_PRACTICE_CLIENT_PORTAL_KEY
        ).update_all(turned_off_at: Time.current, off_reason: "Paused")
      end
      get "/api/v1/tax_portal/context",
        headers: jwt_headers(sub: dual_payroll_user.clerk_id, azp: payroll_origin)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body).to eq({ "error" => "Not found" })
    end
  end

  describe "ClerkAuthenticatable portal origin expansion & /api/v1/auth/me workspace switcher" do
    let!(:client_b) { create_tax_client!(org_b, first_name: "SwitcherTaxpayer") }
    let!(:link_b) { create_active_link!(org: org_b, client: client_b, user: dual_payroll_user, relationship: "self") }

    before do
      activate_portal!(org_a, admin_a)
      activate_portal!(org_b, admin_b)
    end

    it "permits dual-role user with active link on /api/v1/auth/me from that org's portal origin while fencing all Payroll routes" do
      # Permitted on /api/v1/auth/me with MFA, returns workspace switcher URLs built from TAX_PORTAL_BASE_DOMAIN.
      get "/api/v1/auth/me",
        headers: jwt_headers(sub: dual_payroll_user.clerk_id, azp: org_b_portal_origin)
      expect(response).to have_http_status(:ok), response.body
      body = response.parsed_body
      expect(body.dig("roles", "tax_client_links_count")).to eq(1)
      expect(body.fetch("tax_portal_workspaces")).to eq([
        {
          "organization_id" => org_b.id,
          "organization_name" => "Coral Tax Advisory",
          "portal_host_label" => "coral-tax",
          "portal_url" => org_b_portal_origin,
          "links_count" => 1
        }
      ])
      expect(body.fetch("tax_portal_links").first).to include(
        "id" => link_b.id,
        "organization_id" => org_b.id,
        "portal_url" => org_b_portal_origin,
        "relationship" => "self"
      )
      expect(body.to_json).not_to include("SwitcherTaxpayer")
      # Portal-origin /auth/me never leaks Payroll workspace fields even for dual-role users.
      expect(body.dig("user", "company_id")).to be_nil
      expect(body.dig("user", "assigned_company_ids")).to eq([])
      expect(body.dig("user", "capabilities")).to eq([])
      expect(body["features"]).to be_nil
      expect(body["entitlements"]).to be_nil

      # Still requires MFA on /api/v1/auth/me when presenting a portal origin token even if REQUIRE_MFA=false.
      get "/api/v1/auth/me",
        headers: jwt_headers(sub: dual_payroll_user.clerk_id, azp: org_b_portal_origin, fva: [ 0, -1 ], two_factor_enabled: true)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["mfa_required"]).to be(true)
      expect(response.parsed_body["mfa_verified"]).to be(false)
      expect(response.parsed_body["code"]).to eq("mfa_required")

      # Still refused on Org A's portal origin (no link in Org A).
      get "/api/v1/auth/me",
        headers: jwt_headers(sub: dual_payroll_user.clerk_id, azp: org_a_portal_origin)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("tax_portal_origin_forbidden")

      # Portal origin token is STILL fenced out of ALL Payroll and Tax Practice routes!
      [
        [ :get, "/api/v1/companies" ],
        [ :get, "/api/v1/client/employees" ],
        [ :get, "/api/v1/admin/users" ],
        [ :get, "/api/v1/tax_practice/context" ]
      ].each do |verb, path|
        public_send(verb, path, headers: jwt_headers(sub: dual_payroll_user.clerk_id, azp: org_b_portal_origin))
        expect(response).to have_http_status(:forbidden), "expected 403 on #{path}"
        expect(response.parsed_body["code"]).to eq("tax_portal_origin_forbidden")
      end
    end

    it "strictly suppresses tax_client_links_count and portal workspaces during View-As sessions" do
      super_admin = create(:user, organization: org_a, company: company_a, role: :super_admin,
        clerk_id: "user_p302_sa", view_as_allowed: true)
      create_active_link!(org: org_b, client: client_b, user: super_admin, relationship: "authorized_representative",
        authorization_basis: "form_2848_poa")

      raw_grant_token = SecureRandom.urlsafe_base64(32)
      TenantScope.as_system(reason: "Create View-As grant for p3.02 switcher suppression spec") do
        ViewAsGrant.create!(
          staff_user: super_admin,
          company: company_a,
          target_user: dual_payroll_user,
          mode: "view_only",
          reason: "Support check",
          token_digest: Digest::SHA256.hexdigest(raw_grant_token),
          expires_at: 25.minutes.from_now
        )
      end

      get "/api/v1/auth/me",
        headers: jwt_headers(
          sub: super_admin.clerk_id,
          azp: payroll_origin,
          extra_headers: { ViewAsGrant::HEADER => raw_grant_token }
        )
      expect(response).to have_http_status(:ok), response.body
      body = response.parsed_body
      expect(body.dig("roles", "tax_client_links_count")).to eq(0)
      expect(body.fetch("tax_portal_links")).to eq([])
      expect(body.fetch("tax_portal_workspaces")).to eq([])
    end
  end
end
