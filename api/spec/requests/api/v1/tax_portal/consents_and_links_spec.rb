# frozen_string_literal: true

require "rails_helper"

# p3.04 (#985): §7216 consents and account links in the Tax Client Portal,
# under acting-link authority. Every active link views consents; signing,
# revoking and link management follow TaxPortal::ActingLinkAuthority.
RSpec.describe "Tax Client Portal consents and account links", type: :request do
  let(:base_domain) { "portal-base.example.test" }
  let(:issuer) { "https://clerk.example.test" }
  let(:portal_origin) { "https://harbor-tax.portal.#{base_domain}" }
  let(:signing_key) { OpenSSL::PKey::RSA.generate(2048) }
  let(:jwk) { JWT::JWK.new(signing_key) }
  let(:jwks_fetch) { ->(_uri) { [ 200, { "keys" => [ jwk.export.deep_stringify_keys ] } ] } }

  let!(:org) { create(:organization, name: "Harbor Tax Services", portal_host_label: "harbor-tax") }
  let!(:company) { create(:company, organization: org, name: "Harbor Employer Co") }
  let!(:admin) { create(:user, organization: org, company: company, role: :org_admin, clerk_id: "user_p304_admin") }
  let!(:client) { create_tax_client!(first_name: "Primary", filing_status: "married_filing_jointly") }
  let!(:other_client) { create_tax_client!(first_name: "Neighbor") }
  let!(:tax_return) { as_tax_staff(org) { TaxReturn.create!(organization: org, tax_client: client, tax_year: 2026, portal_visible: true) } }
  let!(:evidence) { clean_tax_document!(tax_return) }
  let!(:taxpayer) { portal_user!("taxpayer") }
  let!(:self_link) { active_link!(client, taxpayer, invited_email: "taxpayer.p304@example.test") }

  around do |example|
    previous = ENV.to_h.slice("TAX_PORTAL_BASE_DOMAIN", "REQUIRE_MFA", "CLERK_SECRET_KEY")
    ENV["TAX_PORTAL_BASE_DOMAIN"] = base_domain
    ENV["REQUIRE_MFA"] = "false"
    ENV.delete("CLERK_SECRET_KEY")
    TaxPortalOriginRegistry.invalidate!
    RlsDatabase.reset_isolated_runtime_cache!
    example.run
  ensure
    %w[TAX_PORTAL_BASE_DOMAIN REQUIRE_MFA CLERK_SECRET_KEY].each { |key| previous.key?(key) ? ENV[key] = previous[key] : ENV.delete(key) }
    TaxPortalOriginRegistry.invalidate!
    RlsDatabase.reset_isolated_runtime_cache!
  end

  before do
    verifier = ClerkTokenVerifier.new(
      env: { "CLERK_ISSUER" => issuer, "CLERK_AUTHORIZED_PARTIES" => "https://payroll.example.test",
             "TAX_PORTAL_BASE_DOMAIN" => base_domain },
      cache: ActiveSupport::Cache::MemoryStore.new, http_get: jwks_fetch
    )
    allow(ClerkTokenVerifier).to receive(:new).and_return(verifier)
    TenantScope.as_system(reason: "Activate client portal switch in p3.04 spec") do
      OrganizationModuleSwitch.create!(organization: org, key: OrganizationModuleSwitch::TAX_PRACTICE_CLIENT_PORTAL_KEY,
        turned_on_at: Time.current, turned_on_by: admin)
    end
    TaxPortalOriginRegistry.invalidate!
  end

  def create_tax_client!(first_name:, client_type: "individual", filing_status: nil)
    attributes = client_type == "business" ? { business_name: "#{first_name} Holdings LLC" } : { first_name: first_name, last_name: "Taxpayer" }
    as_tax_staff(org) do
      TaxClient.create!(organization: org, client_type: client_type, filing_status: filing_status,
        email: "#{first_name.downcase}.#{SecureRandom.hex(3)}@example.test", **attributes)
    end
  end

  def portal_user!(label)
    create(:user, organization: org, company: nil, role: :tax_client, clerk_id: "user_p304_#{label}",
      email: "#{label}.p304@example.test", name: "Synthetic #{label.capitalize}")
  end

  def active_link!(tax_client, user, relationship: "self", basis: nil, consent: nil, invited_email: nil)
    as_tax_staff(org) do
      TaxClientAccountLink.create!(organization: org, tax_client: tax_client, user: user, relationship: relationship,
        authorization_basis: basis, tax_return_consent: consent, status: "active", accepted_at: Time.current,
        invited_email: invited_email)
    end
  end

  def headers_for(user, link: nil)
    claims = { sub: user.clerk_id, iss: issuer, azp: portal_origin, exp: 5.minutes.from_now.to_i, iat: Time.current.to_i,
               sid: "sess_p304", fva: [ 0, 0 ], two_factor_enabled: true }
    token = JWT.encode(claims, signing_key, "RS256", kid: jwk.kid)
    headers = { "Authorization" => "Bearer #{token}", "Origin" => portal_origin, "REMOTE_ADDR" => "192.0.2.44",
                "User-Agent" => "p3.04 spec" }
    link ? headers.merge("X-Tax-Portal-Link-Id" => link.id.to_s) : headers
  end

  def current_version(purpose)
    TaxComplianceTemplate::DEFAULTS.fetch(purpose).fetch(:version)
  end

  def sign!(user, purpose: "portal_third_party_access", **body)
    payload = { typed_signature_name: "Primary Taxpayer", affirmative_consent: true, disclosure_version: current_version(purpose),
                recipient_name: "Authorized Helper", tax_year: 2026 }.merge(body).compact
    post "/api/v1/tax_portal/consents/#{purpose}/sign", params: payload, headers: headers_for(user), as: :json
  end

  def staff_consent!(purpose: "portal_third_party_access", tax_client: client, **attributes)
    evidence_doc = tax_client == client ? evidence : other_evidence
    recipient = TaxReturnConsent.kind_for(purpose) == "disclosure" ? { recipient_name: "Authorized Helper" } : {}
    tax_consent!(tax_client, evidence_doc, purpose: purpose, **recipient, **attributes)
  end

  def other_evidence
    @other_evidence ||= begin
      other_return = as_tax_staff(org) { TaxReturn.create!(organization: org, tax_client: other_client, tax_year: 2026) }
      clean_tax_document!(other_return)
    end
  end

  def entries(action)
    tax_audit_entries.select { |entry| entry.action == action }
  end

  def reloaded(record)
    TenantScope.as_tax_system(reason: "Read p3.04 spec record", actor: "spec") { record.class.find(record.id) }
  end

  describe "consents" do
    it "lists only the acting profile's consents with capability flags, and 404s another client's consent" do
      own = staff_consent!(tax_year: 2026)
      foreign = staff_consent!(tax_client: other_client)

      get "/api/v1/tax_portal/consents", headers: headers_for(taxpayer)
      expect(response).to have_http_status(:ok), response.body
      expect(response.headers["Cache-Control"]).to eq("private, no-store")
      body = response.parsed_body
      expect(body.fetch("consents").pluck("id")).to eq([ own.id ])
      expect(body.fetch("consents").first).to include("can_sign" => false, "can_revoke" => true, "status" => "active",
        "signature_method" => "staff_offline")
      expect(body.fetch("consents").first).not_to have_key("signer_ip_hash")
      forms = body.fetch("consent_forms")
      expect(forms.pluck("id")).to eq([ "portal_third_party_access" ])
      expect(forms.first).to include("can_sign" => true, "recipient_required" => true,
        "disclosure_version" => current_version("portal_third_party_access"))
      expect(forms.first.fetch("preview_text")).to include("Harbor Tax Services", "Primary Taxpayer", "1-800-366-4484")
      expect(forms.first.fetch("preview_text")).not_to match(/\{\{/)

      get "/api/v1/tax_portal/consents/#{own.id}", headers: headers_for(taxpayer)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("consent")).to include("id" => own.id, "disclosure_text" => nil,
        "disclosure_text_verified" => false)

      get "/api/v1/tax_portal/consents/#{foreign.id}", headers: headers_for(taxpayer)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body).to eq("error" => "Not found")
      post "/api/v1/tax_portal/consents/#{foreign.id}/revoke", headers: headers_for(taxpayer), as: :json
      expect(response).to have_http_status(:not_found)
      expect(reloaded(foreign).revoked_at).to be_nil

      expect(entries("api/v1/tax_portal/consents#index").last).to have_attributes(outcome: "success", actor_type: "tax_client",
        actor_user_id: taxpayer.id, organization_id: org.id, tax_client_id: client.id)
      expect(entries("api/v1/tax_portal/consents#show").map(&:outcome)).to eq(%w[success denied])
    end

    it "records a portal e-signed consent with typed name, time, IP hash and user agent, then returns its verbatim text" do
      sign!(taxpayer)
      expect(response).to have_http_status(:created), response.body
      body = response.parsed_body.fetch("consent")
      expect(body).to include("signature_method" => "portal_esign", "signer_name" => "Primary Taxpayer", "signed_by_you" => true,
        "purpose_key" => "portal_third_party_access", "consent_kind" => "disclosure", "tax_year" => 2026, "status" => "active",
        "copy_delivery_channel" => "portal", "disclosure_text_verified" => true)
      text = body.fetch("disclosure_text")
      expect(text).to include("/s/ Primary Taxpayer (signed electronically)", "Authorized Helper", "tax year 2026")
      expect(TaxComplianceTemplate.canonical_sha256(text)).to eq(body.fetch("disclosure_text_sha256"))

      consent = reloaded(TaxReturnConsent.new(id: body.fetch("id")))
      expect(consent).to have_attributes(signer_user_id: taxpayer.id, signer_user_agent: "p3.04 spec", created_by_id: nil)
      expect(consent.signer_ip_hash).to match(/\A[0-9a-f]{64}\z/)
      expect(consent.signer_ip_hash).not_to include("192.0.2.44")
      expect(consent.expires_at).to be_within(1.minute).of(consent.granted_at + 365.days)

      get "/api/v1/tax_portal/consents/#{consent.id}", headers: headers_for(taxpayer)
      expect(response.parsed_body.fetch("consent")).to include("disclosure_text" => text, "disclosure_text_verified" => true)

      audit = entries("api/v1/tax_portal/consents#sign").last
      expect(audit).to have_attributes(outcome: "success", event_category: "mutation", resource_id: consent.id.to_s)
      expect(audit.metadata).to include("signed" => true, "acting_basis" => "self", "signed_via" => "portal_esign", "link_id" => self_link.id)
      expect(audit.metadata.to_json).not_to include("Primary Taxpayer", "Authorized Helper")
    end

    it "never double-signs, never re-signs a recorded consent, and refuses an unaffirmed, unsigned or stale form" do
      sign!(taxpayer)
      expect(response).to have_http_status(:created)
      consent_id = response.parsed_body.dig("consent", "id")

      sign!(taxpayer, recipient_name: "authorized helper")
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("tax_consent_already_active")

      post "/api/v1/tax_portal/consents/#{consent_id}/sign", params: { typed_signature_name: "Primary Taxpayer" },
        headers: headers_for(taxpayer), as: :json
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("tax_consent_already_signed")

      revoked = staff_consent!(tax_year: 2025)
      TenantScope.as_tax_system(reason: "Revoke in spec", actor: "spec") { revoked.revoke!(actor: admin, reason: nil) }
      post "/api/v1/tax_portal/consents/#{revoked.id}/sign", params: {}, headers: headers_for(taxpayer), as: :json
      expect(response.parsed_body["code"]).to eq("tax_consent_already_signed")

      sign!(taxpayer, tax_year: 2024, affirmative_consent: false)
      expect(response.parsed_body["code"]).to eq("tax_consent_affirmation_required")
      sign!(taxpayer, tax_year: 2024, typed_signature_name: "  ")
      expect(response.parsed_body["code"]).to eq("tax_consent_signature_required")
      sign!(taxpayer, tax_year: 2024, disclosure_version: "1999.1")
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("tax_consent_form_changed")
      sign!(taxpayer, tax_year: 2024, recipient_name: nil)
      expect(response.parsed_body["code"]).to eq("tax_consent_invalid")
      sign!(taxpayer, purpose: "payroll_entity_link", tax_year: nil, recipient_name: nil)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["code"]).to eq("tax_consent_form_unavailable")
      post "/api/v1/tax_portal/consents/advisory_cross_service/sign", params: {}, headers: headers_for(taxpayer), as: :json
      expect(response).to have_http_status(:not_found)

      expect(TenantScope.as_tax_system(reason: "Count", actor: "spec") { TaxReturnConsent.where(tax_client_id: client.id).count }).to eq(2)
      expect(entries("api/v1/tax_portal/consents#sign").map(&:outcome).tally).to eq("success" => 1, "denied" => 9)
    end

    it "refuses view-only and unauthorized links on signing and revoking with a logged 403, while letting them view" do
      consent = staff_consent!(tax_year: 2026)
      viewers = {
        "form_8821" => active_link!(client, portal_user!("reader"), relationship: "authorized_representative", basis: "form_8821"),
        "form_2848_poa" => active_link!(client, portal_user!("attorney"), relationship: "authorized_representative", basis: "form_2848_poa"),
        "sec_7216_disclosure_consent" => active_link!(client, portal_user!("helper"), relationship: "parent",
          basis: "sec_7216_disclosure_consent", consent: consent)
      }

      viewers.each do |basis, link|
        user = User.find(link.user_id)
        get "/api/v1/tax_portal/consents", headers: headers_for(user)
        expect(response).to have_http_status(:ok), "#{basis}: #{response.body}"
        expect(response.parsed_body.fetch("consents").first).to include("can_revoke" => false)
        expect(response.parsed_body.fetch("consent_forms").pluck("can_sign")).to all(be(false))

        sign!(user)
        expect(response).to have_http_status(:forbidden), basis
        expect(response.parsed_body["code"]).to eq("portal_authority_insufficient")

        post "/api/v1/tax_portal/consents/#{consent.id}/revoke", headers: headers_for(user), as: :json
        expect(response).to have_http_status(:forbidden), basis
        expect(response.parsed_body["code"]).to eq("portal_authority_insufficient")
      end

      expect(reloaded(consent).revoked_at).to be_nil
      denied = (entries("api/v1/tax_portal/consents#sign") + entries("api/v1/tax_portal/consents#revoke"))
      expect(denied.map { |entry| [ entry.outcome, entry.http_status, entry.metadata["acting_basis"] ] }.uniq.sort)
        .to eq(viewers.keys.sort.map { |basis| [ "denied", 403, basis ] })
    end

    it "lets a joint return spouse sign and revoke only joint-year consents of a married_filing_jointly client" do
      spouse = portal_user!("spouse")
      active_link!(client, spouse, relationship: "spouse", basis: "joint_return_spouse")
      client_wide = staff_consent!

      sign!(spouse, tax_year: nil)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("portal_authority_insufficient")
      post "/api/v1/tax_portal/consents/#{client_wide.id}/revoke", headers: headers_for(spouse), as: :json
      expect(response).to have_http_status(:forbidden)

      sign!(spouse, tax_year: nil, tax_return_id: tax_return.id, typed_signature_name: "Spouse Taxpayer")
      expect(response).to have_http_status(:created), response.body
      joint = response.parsed_body.dig("consent", "id")
      post "/api/v1/tax_portal/consents/#{joint}/revoke", params: { reason: "Changed my mind" }, headers: headers_for(spouse), as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("consent", "status")).to eq("revoked")

      as_tax_staff(org) { client.update!(filing_status: "married_filing_separately") }
      sign!(spouse, tax_year: 2026, typed_signature_name: "Spouse Taxpayer")
      expect(response).to have_http_status(:forbidden)
    end

    it "lets an entity officer sign for a business client only" do
      business = create_tax_client!(first_name: "Reef", client_type: "business")
      officer = portal_user!("officer")
      active_link!(business, officer, relationship: "business_owner", basis: "entity_officer")
      individual_officer = portal_user!("misfiled")
      active_link!(other_client, individual_officer, relationship: "business_owner", basis: "entity_officer")

      get "/api/v1/tax_portal/consents", headers: headers_for(officer)
      expect(response.parsed_body.fetch("consent_forms").pluck("id")).to eq(%w[payroll_entity_link portal_third_party_access])

      sign!(officer, purpose: "payroll_entity_link", tax_year: nil, recipient_name: nil, typed_signature_name: "Reef Officer")
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body.fetch("consent")).to include("consent_kind" => "use", "tax_year" => nil)
      expect(response.parsed_body.dig("consent", "disclosure_text")).to include("Reef Holdings LLC", "all tax years")

      sign!(individual_officer, typed_signature_name: "Misfiled Officer")
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("portal_authority_insufficient")
    end

    it "revokes a consent at once, ends the access it authorized, and 409s a second revoke" do
      consent = staff_consent!(tax_year: 2026)
      helper = portal_user!("helper")
      helper_link = active_link!(client, helper, relationship: "parent", basis: "sec_7216_disclosure_consent", consent: consent)

      get "/api/v1/tax_portal/consents", headers: headers_for(helper)
      expect(response).to have_http_status(:ok)

      post "/api/v1/tax_portal/consents/#{consent.id}/revoke", params: { reason: "No longer needed" },
        headers: headers_for(taxpayer), as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("revoked_link_ids")).to eq([ helper_link.id ])
      expect(reloaded(consent)).to have_attributes(revoked_by_id: taxpayer.id, revocation_reason: "No longer needed")
      expect(reloaded(helper_link)).to have_attributes(status: "revoked", revoked_by_id: taxpayer.id)

      get "/api/v1/tax_portal/consents", headers: headers_for(helper)
      expect(response).to have_http_status(:not_found)

      post "/api/v1/tax_portal/consents/#{consent.id}/revoke", headers: headers_for(taxpayer), as: :json
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("tax_consent_already_revoked")
      expect(entries("api/v1/tax_portal/consents#revoke").map(&:outcome)).to eq(%w[success denied])
    end
  end

  describe "account links" do
    let!(:attorney) { portal_user!("attorney") }
    let!(:attorney_link) do
      active_link!(client, attorney, relationship: "authorized_representative", basis: "form_2848_poa",
        invited_email: "attorney.p304@example.test")
    end
    let!(:pending) do
      as_tax_staff(org) do
        TaxClientAccountLink.create!(organization: org, tax_client: client, relationship: "spouse",
          authorization_basis: "joint_return_spouse", status: "invited", invite_token_digest: "e" * 64,
          invite_expires_at: 7.days.from_now, invited_email: "pending.spouse@example.test", invited_by: admin)
      end
    end
    let!(:foreign_link) { active_link!(other_client, portal_user!("neighbor"), relationship: "parent", basis: "form_8821") }

    it "lists the profile's links with masked emails, never the invite digest, and the caller's capabilities" do
      get "/api/v1/tax_portal/account_links", headers: headers_for(taxpayer)
      expect(response).to have_http_status(:ok), response.body
      body = response.parsed_body
      expect(body["can_manage_links"]).to be(true)
      links = body.fetch("links").index_by { |link| link["id"] }
      expect(links.keys).to contain_exactly(self_link.id, attorney_link.id, pending.id)
      expect(links[self_link.id]).to include("current" => true, "can_revoke" => false, "email" => "t***4@example.test")
      expect(links[attorney_link.id]).to include("status" => "active", "can_revoke" => true)
      expect(links[pending.id]).to include("status" => "invited", "can_revoke" => true)
      expect(response.body).not_to include("e" * 64, "invite_token_digest", "pending.spouse@")

      get "/api/v1/tax_portal/account_links", headers: headers_for(attorney)
      expect(response.parsed_body["can_manage_links"]).to be(false)
      expect(response.parsed_body.fetch("links").pluck("can_revoke")).to all(be(false))
    end

    it "lets the taxpayer revoke a non-self link at once, but never a self link or another client's link" do
      post "/api/v1/tax_portal/account_links/#{attorney_link.id}/revoke", params: { reason: "Engagement ended" },
        headers: headers_for(taxpayer), as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("link", "status")).to eq("revoked")
      expect(reloaded(attorney_link)).to have_attributes(status: "revoked", revoked_by_id: taxpayer.id,
        revocation_reason: "Engagement ended")

      get "/api/v1/tax_portal/consents", headers: headers_for(attorney)
      expect(response).to have_http_status(:not_found)

      post "/api/v1/tax_portal/account_links/#{attorney_link.id}/revoke", headers: headers_for(taxpayer), as: :json
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("portal_link_already_revoked")

      post "/api/v1/tax_portal/account_links/#{pending.id}/revoke", headers: headers_for(taxpayer), as: :json
      expect(response).to have_http_status(:ok)
      expect(reloaded(pending)).to have_attributes(status: "revoked", invite_token_digest: nil)

      post "/api/v1/tax_portal/account_links/#{self_link.id}/revoke", headers: headers_for(taxpayer), as: :json
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("portal_self_link_admin_only")

      post "/api/v1/tax_portal/account_links/#{foreign_link.id}/revoke", headers: headers_for(taxpayer), as: :json
      expect(response).to have_http_status(:not_found)
      expect(reloaded(foreign_link).status).to eq("active")

      expect(entries("api/v1/tax_portal/account_links#revoke").map { |entry| [ entry.outcome, entry.http_status ] })
        .to eq([ [ "success", nil ], [ "denied", 409 ], [ "success", nil ], [ "denied", 403 ], [ "denied", 404 ] ])
    end

    it "refuses view-only and other non-managing links with a logged 403" do
      reader = portal_user!("reader")
      active_link!(client, reader, relationship: "authorized_representative", basis: "form_8821")

      post "/api/v1/tax_portal/account_links/#{pending.id}/revoke", headers: headers_for(reader), as: :json
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("portal_view_only_link")

      post "/api/v1/tax_portal/account_links/#{pending.id}/revoke", headers: headers_for(attorney), as: :json
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("portal_authority_insufficient")
      expect(reloaded(pending).status).to eq("invited")
    end

    it "lets an entity officer manage a business client's non-self links" do
      business = create_tax_client!(first_name: "Reef", client_type: "business")
      officer = portal_user!("officer")
      active_link!(business, officer, relationship: "business_owner", basis: "entity_officer")
      bookkeeper = active_link!(business, portal_user!("bookkeeper"), relationship: "authorized_representative", basis: "form_8821")

      post "/api/v1/tax_portal/account_links/#{bookkeeper.id}/revoke", headers: headers_for(officer), as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(reloaded(bookkeeper).status).to eq("revoked")
    end
  end

  context "under the payroll_app runtime role with RLS enforced", :rls do
    include EnforcedRlsHelpers

    let(:connection) { ActiveRecord::Base.connection }

    it "signs and revokes consents and revokes links from the portal" do
      consent = staff_consent!(tax_year: 2026)
      helper_link = active_link!(client, portal_user!("helper"), relationship: "parent", basis: "sec_7216_disclosure_consent",
        consent: consent)
      attorney_link = active_link!(client, portal_user!("attorney"), relationship: "authorized_representative", basis: "form_2848_poa")
      allow(RlsContextGuard).to receive(:mode).and_return("raise")
      enforce_as_runtime_role!

      get "/api/v1/tax_portal/consents", headers: headers_for(taxpayer)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("consents").pluck("id")).to eq([ consent.id ])

      sign!(taxpayer, tax_year: 2025)
      expect(response).to have_http_status(:created), response.body

      post "/api/v1/tax_portal/consents/#{consent.id}/revoke", headers: headers_for(taxpayer), as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("revoked_link_ids")).to eq([ helper_link.id ])

      post "/api/v1/tax_portal/account_links/#{attorney_link.id}/revoke", headers: headers_for(taxpayer), as: :json
      expect(response).to have_http_status(:ok), response.body

      get "/api/v1/tax_portal/account_links", headers: headers_for(taxpayer)
      expect(response.parsed_body.fetch("links").to_h { |link| [ link["id"], link["status"] ] })
        .to include(helper_link.id => "revoked", attorney_link.id => "revoked", self_link.id => "active")
    end
  end
end
