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

  def current_digest(purpose)
    TaxComplianceTemplate::DEFAULTS.fetch(purpose).fetch(:body_sha256)
  end

  def sign!(user, purpose: "portal_third_party_access", **body)
    payload = { typed_signature_name: "Primary Taxpayer", affirmative_consent: true, disclosure_version: current_version(purpose),
                template_sha256: current_digest(purpose), recipient_name: "Authorized Helper", tax_year: 2026,
                recipient_email: "Helper@Example.test ", recipient_relationship: "relative" }.merge(body).compact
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
      expect(forms.first).to include("can_sign" => true, "recipient_required" => true, "scope" => "client_or_year",
        "disclosure_version" => current_version("portal_third_party_access"),
        "template_sha256" => current_digest("portal_third_party_access"))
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
      expect(entries("api/v1/tax_portal/consents#show").map { |entry| [ entry.event_category, entry.outcome ] })
        .to eq([ %w[read success], %w[security denied] ])
      expect(tax_audit_entries.map(&:event_category)).not_to include("system_scope")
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

      get "/api/v1/tax_portal/consents/#{consent.id}/download", headers: headers_for(taxpayer)
      expect(response).to have_http_status(:ok)
      expect(response.headers["Content-Disposition"]).to include("attachment", "section-7216-consent-#{consent.id}.txt")
      expect(response.headers["Cache-Control"]).to eq("private, no-store")
      expect(response.body).to eq(text)
      expect(consent.rendered_disclosure_text).to eq(text)

      # A firm or client rename never changes the signed copy.
      org.update!(name: "Renamed Tax Firm")
      as_tax_staff(org) { client.update!(first_name: "Renamed") }
      get "/api/v1/tax_portal/consents/#{consent.id}/download", headers: headers_for(taxpayer)
      expect(response.body).to eq(text)
      expect(entries("api/v1/tax_portal/consents#download").last).to have_attributes(event_category: "download", outcome: "success")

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
      sign!(taxpayer, tax_year: 2024, template_sha256: "0" * 64)
      expect(response.parsed_body["code"]).to eq("tax_consent_form_changed")
      sign!(taxpayer, tax_year: nil, tax_return_id: tax_return.id)
      expect(response.parsed_body["code"]).to eq("tax_consent_invalid")
      sign!(taxpayer, tax_year: 2024, recipient_name: nil)
      expect(response.parsed_body["code"]).to eq("tax_consent_invalid")
      sign!(taxpayer, purpose: "payroll_entity_link", tax_year: nil, recipient_name: nil)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["code"]).to eq("tax_consent_form_unavailable")
      post "/api/v1/tax_portal/consents/advisory_cross_service/sign", params: {}, headers: headers_for(taxpayer), as: :json
      expect(response).to have_http_status(:not_found)

      expect(TenantScope.as_tax_system(reason: "Count", actor: "spec") { TaxReturnConsent.where(tax_client_id: client.id).count }).to eq(2)
      expect(entries("api/v1/tax_portal/consents#sign").map(&:outcome).tally).to eq("success" => 1, "denied" => 11)
    end

    it "refuses view-only and unauthorized links on signing and revoking with a logged 403, while letting them view" do
      consent = staff_consent!(tax_year: 2026)
      viewers = {
        "form_8821" => active_link!(client, portal_user!("reader"), relationship: "authorized_representative", basis: "form_8821"),
        "form_2848_poa" => active_link!(client, portal_user!("attorney"), relationship: "authorized_representative", basis: "form_2848_poa"),
        "sec_7216_disclosure_consent" => active_link!(client, portal_user!("helper"), relationship: "parent",
          basis: "sec_7216_disclosure_consent", consent: consent)
      }

      codes = { "form_8821" => "portal_view_only_link", "form_2848_poa" => "portal_authority_insufficient",
                "sec_7216_disclosure_consent" => "portal_view_only_link" }
      TenantScope.as_tax_system(reason: "Publish spec evidence to the portal", actor: "spec") do
        TaxReturnDocument.where(id: evidence.id).update_all(client_visible: true)
      end
      viewers.each do |basis, link|
        user = User.find(link.user_id)
        get "/api/v1/tax_portal/consents", headers: headers_for(user)
        expect(response).to have_http_status(:ok), "#{basis}: #{response.body}"
        expect(response.parsed_body.fetch("consents").first).to include("can_revoke" => false)
        expect(response.parsed_body.fetch("consent_forms").pluck("can_sign")).to all(be(false))

        # Refused before the form or body is looked at.
        post "/api/v1/tax_portal/consents/portal_third_party_access/sign", params: {}, headers: headers_for(user), as: :json
        expect(response).to have_http_status(:forbidden), basis
        expect(response.parsed_body["code"]).to eq(codes.fetch(basis))

        post "/api/v1/tax_portal/consents/#{consent.id}/revoke", headers: headers_for(user), as: :json
        expect(response).to have_http_status(:forbidden), basis
        expect(response.parsed_body["code"]).to eq(codes.fetch(basis))

        get "/api/v1/tax_portal/consents/#{consent.id}/download", headers: headers_for(user)
        expect(response).to have_http_status(:ok), basis
        expect(response.parsed_body.fetch("url")).to be_present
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

      get "/api/v1/tax_portal/consents", headers: headers_for(spouse)
      expect(response.parsed_body.fetch("consent_forms").first).to include("scope" => "year", "can_sign" => true)

      sign!(spouse, tax_year: 2026, typed_signature_name: "Spouse Taxpayer")
      expect(response).to have_http_status(:created), response.body
      joint = response.parsed_body.dig("consent", "id")
      post "/api/v1/tax_portal/consents/#{joint}/revoke", params: { reason: "Changed my mind" }, headers: headers_for(spouse), as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("consent", "status")).to eq("revoked")

      as_tax_staff(org) { client.update!(filing_status: "married_filing_separately") }
      sign!(spouse, tax_year: 2025, typed_signature_name: "Spouse Taxpayer")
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
      expect(entries("api/v1/tax_portal/consents#revoke").map { |entry| [ entry.outcome, entry.resource_type ] })
        .to eq([ %w[success TaxReturnConsent], %w[success TaxClientAccountLink], %w[denied TaxReturnConsent] ])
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
      expect(response.parsed_body.fetch("links").pluck("id", "current", "can_revoke")).to eq([ [ attorney_link.id, true, false ] ])
      expect(response.body).not_to include("t***4", "p***e")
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

    describe "who can see these taxes now" do
      def access_for(user)
        get "/api/v1/tax_portal/account_links", headers: headers_for(user)
        expect(response).to have_http_status(:ok), response.body
        response.parsed_body.fetch("links").to_h { |link| [ link["id"], link["access"] ] }
      end

      def opens?(user)
        get "/api/v1/tax_portal/consents", headers: headers_for(user)
        response.status == 200
      end

      it "calls a link open only while its person can really open the taxes" do
        consent = staff_consent!(tax_year: 2026)
        helper = portal_user!("helper")
        helper_link = active_link!(client, helper, relationship: "parent", basis: "sec_7216_disclosure_consent", consent: consent)
        as_tax_staff(org) { pending.update!(invite_expires_at: 1.minute.ago) }
        fresh = as_tax_staff(org) do
          TaxClientAccountLink.create!(organization: org, tax_client: client, relationship: "parent", authorization_basis: "form_8821",
            status: "invited", invite_token_digest: "f" * 64, invite_expires_at: 7.days.from_now,
            invited_email: "fresh.parent@example.test", invited_by: admin)
        end
        expect(access_for(taxpayer)).to eq(self_link.id => "now", attorney_link.id => "now", helper_link.id => "now",
          pending.id => "expired", fresh.id => "waiting")
        expect([ opens?(helper), opens?(attorney) ]).to eq([ true, true ])

        # The consent ends but its link is still marked active, and the other person's sign-in is turned off.
        as_tax_staff(org) { consent.revoke!(actor: admin, reason: "Spec") }
        attorney.update!(active: false)
        expect(reloaded(helper_link).status).to eq("active")
        expect(access_for(taxpayer)).to include(self_link.id => "now", attorney_link.id => "ended", helper_link.id => "ended")
        expect(opens?(helper)).to be(false)

        post "/api/v1/tax_portal/account_links/#{helper_link.id}/revoke", headers: headers_for(taxpayer), as: :json
        expect(response.parsed_body.fetch("link")).to include("status" => "revoked", "access" => "ended")
      end

      it "tells a view-only person, an attorney and a spouse only about themselves" do
        reader = portal_user!("reader")
        reader_link = active_link!(client, reader, relationship: "parent", basis: "form_8821")
        spouse = portal_user!("spouse")
        spouse_link = active_link!(client, spouse, relationship: "spouse", basis: "joint_return_spouse")
        { reader => reader_link, attorney => attorney_link, spouse => spouse_link }.each do |user, link|
          expect(access_for(user)).to eq(link.id => "now")
          expect(response.parsed_body["can_manage_links"]).to be(false)
        end
      end

      it "says nothing to a spouse whose sharing ended, another client, staff, or somebody signed out" do
        spouse = portal_user!("spouse")
        spouse_link = active_link!(client, spouse, relationship: "spouse", basis: "joint_return_spouse")
        as_tax_staff(org) { spouse_link.revoke!(actor: admin, reason: "Spec") }
        payroll = create(:user, organization: org, company: company, role: :admin, clerk_id: "user_p304_payroll")
        outsider = create(:user, organization: create(:organization, portal_host_label: "reef-tax"), company: nil, role: :tax_client,
          clerk_id: "user_p304_outsider", email: "outsider.p304@example.test")

        [ spouse, admin, payroll, outsider ].each do |user|
          get "/api/v1/tax_portal/account_links", headers: headers_for(user)
          expect(response.status).to be_in([ 401, 403, 404 ]), user.clerk_id
          expect(response.body).not_to include("access", "links"), user.clerk_id
        end
        get "/api/v1/tax_portal/account_links", headers: { "Origin" => portal_origin }
        expect(response).to have_http_status(:unauthorized)
        expect(access_for(foreign_link.user)).to eq(foreign_link.id => "now")
      end
    end

    it "lets an entity officer manage a business client's non-self links" do
      business = create_tax_client!(first_name: "Reef", client_type: "business")
      officer = portal_user!("officer")
      officer_link = active_link!(business, officer, relationship: "business_owner", basis: "entity_officer")
      bookkeeper = active_link!(business, portal_user!("bookkeeper"), relationship: "authorized_representative", basis: "form_8821")

      post "/api/v1/tax_portal/account_links/#{bookkeeper.id}/revoke", headers: headers_for(officer), as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(reloaded(bookkeeper).status).to eq("revoked")

      post "/api/v1/tax_portal/account_links/#{officer_link.id}/revoke", headers: headers_for(officer), as: :json
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("portal_own_link_admin_only")
      expect(reloaded(officer_link).status).to eq("active")
    end
  end

  it "takes a staff invitation through portal redemption to an immediate 404 after staff revoke it" do
    tax_admin = create(:user, organization: org, company: nil, role: :tax_only, clerk_id: "user_p304_tax_admin")
    tax_workspace_on!(org)
    tax_grant!(tax_admin, org, tax_role: "admin")
    staff_headers = tax_sign_in(tax_admin)

    post "/api/v1/tax_practice/clients/#{client.id}/portal_access/invitations",
      params: { invitation: { relationship: "spouse", authorization_basis: "joint_return_spouse",
                              invited_email: "spouse.p304@example.test" } }, headers: staff_headers, as: :json
    expect(response).to have_http_status(:created), response.body
    token = response.parsed_body.fetch("invite_token")
    link_id = response.parsed_body.dig("link", "id")

    spouse = portal_user!("spouse")
    post "/api/v1/tax_portal/invitations/redeem", params: { token: token }, headers: headers_for(spouse), as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("link", "id")).to eq(link_id)

    get "/api/v1/tax_portal/consents", headers: headers_for(spouse)
    expect(response).to have_http_status(:ok), response.body

    post "/api/v1/tax_practice/clients/#{client.id}/portal_access/#{link_id}/revoke", headers: staff_headers, as: :json
    expect(response).to have_http_status(:ok), response.body

    get "/api/v1/tax_portal/consents", headers: headers_for(spouse)
    expect(response).to have_http_status(:not_found)
    expect(response.parsed_body).to eq("error" => "Not found")
  end

  context "under the payroll_app runtime role with RLS enforced", :rls do
    include EnforcedRlsHelpers

    let(:connection) { ActiveRecord::Base.connection }

    def publish_template!(organization, version)
      defaults = TaxComplianceTemplate::DEFAULTS.fetch("payroll_entity_link")
      TenantScope.with_tax_staff(organization.id) do
        TaxComplianceTemplate.create!(organization: organization, template_key: "payroll_entity_link", version: version,
          title: defaults.fetch(:title), body_text: defaults.fetch(:body_text)).publish!(actor: nil, change_note: "Spec publish")
      end
    end

    def insert_esign!(**attributes)
      now = Time.current
      row = {
        organization_id: org.id, tax_client_id: client.id, consent_kind: "use", purpose_key: "advisory_cross_service",
        tax_year: 2026, disclosure_version: "1", disclosure_text_sha256: Digest::SHA256.hexdigest("Signed text"), signature_method: "portal_esign",
        signer_name: "Signer Sample", signer_user_id: taxpayer.id, signer_ip_hash: "b" * 64, signer_user_agent: "spec",
        rendered_disclosure_text: "Signed text", granted_at: now, expires_at: 1.year.from_now, copy_delivered_at: now, copy_delivery_channel: "portal",
        created_at: now, updated_at: now
      }
      connection.transaction(requires_new: true) { TaxReturnConsent.insert_all!([ row.merge(attributes) ]) }
    end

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
      signed_id = response.parsed_body.dig("consent", "id")
      get "/api/v1/tax_portal/consents/#{signed_id}/download", headers: headers_for(taxpayer)
      expect(response).to have_http_status(:ok)

      post "/api/v1/tax_portal/consents/#{consent.id}/revoke", headers: headers_for(taxpayer), as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("revoked_link_ids")).to eq([ helper_link.id ])

      post "/api/v1/tax_portal/account_links/#{attorney_link.id}/revoke", headers: headers_for(taxpayer), as: :json
      expect(response).to have_http_status(:ok), response.body

      get "/api/v1/tax_portal/account_links", headers: headers_for(taxpayer)
      expect(response.parsed_body.fetch("links").to_h { |link| [ link["id"], link["status"] ] })
        .to include(helper_link.id => "revoked", attorney_link.id => "revoked", self_link.id => "active")
    end

    it "isolates every other organization's and client's rows from a portal session, and keeps the consent guard on" do
      other_org = create(:organization, name: "Coral Tax Advisory", portal_host_label: "coral-tax")
      foreign_client = TenantScope.with_tax_staff(other_org.id) do
        TaxClient.create!(organization: other_org, first_name: "Foreign", last_name: "Taxpayer")
      end
      TenantScope.with_tax_staff(other_org.id) do
        TaxReturn.create!(organization: other_org, tax_client: foreign_client, tax_year: 2026, portal_visible: true)
      end
      publish_template!(other_org, "coral-1")
      neighbor_consent = staff_consent!(tax_client: other_client)
      hidden_return = as_tax_staff(org) { TaxReturn.create!(organization: org, tax_client: client, tax_year: 2024) }
      as_tax_staff(org) do
        TaxComplianceTemplate.create!(organization: org, template_key: "payroll_entity_link", version: "harbor-draft",
          title: "Harbor draft", body_text: "Draft body {{firm_name}}")
      end
      published = publish_template!(org, "harbor-1")
      own = staff_consent!(tax_year: 2026)
      allow(RlsContextGuard).to receive(:mode).and_return("raise")
      enforce_as_runtime_role!

      TenantScope.with_tax_portal(org.id, client.id, link_id: self_link.id) do
        expect(TaxReturnConsent.pluck(:id)).to eq([ own.id ])
        expect(TaxReturnConsent.where(id: neighbor_consent.id).count).to eq(0)
        expect(TaxClient.pluck(:id)).to eq([ client.id ])
        expect(TaxReturn.pluck(:id)).to eq([ tax_return.id ])
        expect(TaxReturn.where(id: hidden_return.id).count).to eq(0)
        expect(TaxComplianceTemplate.pluck(:id)).to eq([ published.id ])

        expect { insert_esign!(revoked_at: Time.current) }.to raise_error(ActiveRecord::StatementInvalid, /tax_return_consent_guarded/)
        expect { insert_esign!(tax_client_id: other_client.id) }.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
        expect { insert_esign!(rendered_disclosure_text: "Not the signed text") }
          .to raise_error(ActiveRecord::StatementInvalid, /signed text must match its SHA-256/)
        insert_esign!
        signed = TaxReturnConsent.where(signature_method: "portal_esign").sole
        expect { connection.transaction(requires_new: true) { TaxReturnConsent.where(id: signed.id).update_all(rendered_disclosure_text: "Changed") } }
          .to raise_error(ActiveRecord::StatementInvalid, /terms never change/)
        expect { connection.transaction(requires_new: true) { TaxReturnConsent.where(id: own.id).update_all(signer_name: "Changed") } }
          .to raise_error(ActiveRecord::StatementInvalid, /tax_return_consent_guarded/)
      end

      TenantScope.with_tax_staff(org.id) do
        expect { insert_esign! }.to raise_error(ActiveRecord::StatementInvalid, /only the taxpayer portal records an e-signed consent/)
      end
    end
  end
end
