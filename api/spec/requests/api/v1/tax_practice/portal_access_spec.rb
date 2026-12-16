# frozen_string_literal: true

require "rails_helper"

# p3.04 (#985): Staff Portal Access. Tax admins invite people to a client's
# Tax Client Portal profile with a single-use token, record the
# authorization basis of non-self links, list links and revoke any at once.
RSpec.describe "Api::V1::TaxPractice::PortalAccess", type: :request do
  let(:organization) { create(:organization, portal_host_label: "harbor-tax") }
  let(:other_org) { create(:organization) }
  let(:tax_admin) { create(:user, organization: organization, company: nil, role: :tax_only, clerk_id: "user_p304_tax_admin") }
  let(:preparer) { create(:user, organization: organization, company: nil, role: :tax_only, clerk_id: "user_p304_preparer") }
  let!(:client) do
    as_tax_staff(organization) do
      TaxClient.create!(organization: organization, first_name: "Primary", last_name: "Taxpayer", filing_status: "single")
    end
  end
  let!(:tax_return) { as_tax_staff(organization) { TaxReturn.create!(organization: organization, tax_client: client, tax_year: 2026) } }
  let!(:document) { clean_tax_document!(tax_return) }
  let(:base_path) { "/api/v1/tax_practice/clients/#{client.id}/portal_access" }

  around do |example|
    previous = ENV.to_h.slice("REQUIRE_MFA", "TAX_PORTAL_BASE_DOMAIN", TaxPortal::EmailHold::ENV_KEY)
    ENV.delete(TaxPortal::EmailHold::ENV_KEY)
    ENV["REQUIRE_MFA"] = "false"
    ENV["TAX_PORTAL_BASE_DOMAIN"] = "portal-base.example.test"
    TaxPortalOriginRegistry.invalidate!
    example.run
  ensure
    [ "REQUIRE_MFA", "TAX_PORTAL_BASE_DOMAIN", TaxPortal::EmailHold::ENV_KEY ].each { |key| previous.key?(key) ? ENV[key] = previous[key] : ENV.delete(key) }
    TaxPortalOriginRegistry.invalidate!
  end

  before do
    RlsDatabase.reset_isolated_runtime_cache!
    tax_workspace_on!(organization)
    client_portal_on!(organization)
    tax_grant!(tax_admin, organization, tax_role: "admin")
    tax_grant!(preparer, organization)
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  def client_portal_on!(org)
    TenantScope.as_system(reason: "Spec client portal switch") do
      OrganizationModuleSwitch.create!(organization: org, key: OrganizationModuleSwitch::TAX_PRACTICE_CLIENT_PORTAL_KEY,
        turned_on_at: Time.current)
    end
  end

  def invite!(invitation, user: tax_admin, path: base_path)
    post "#{path}/invitations", params: { invitation: invitation }, headers: tax_sign_in(user), as: :json
  end

  def stored_links
    as_tax_staff(organization) { TaxClientAccountLink.where(tax_client_id: client.id).order(:id).to_a }
  end

  def portal_consent!
    tax_consent!(client, document, purpose: "portal_third_party_access", recipient_name: "Authorized Helper", tax_year: 2026)
  end

  it "refuses a Tax employee on every route with a logged 403" do
    link = as_tax_staff(organization) do
      TaxClientAccountLink.create!(organization: organization, tax_client: client, relationship: "self", status: "invited",
        invite_token_digest: "a" * 64, invite_expires_at: 7.days.from_now, invited_email: "a.p304@example.test")
    end

    get base_path, headers: tax_sign_in(preparer)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("tax_admin_required")
    invite!({ relationship: "self", invited_email: "taxpayer@example.test" }, user: preparer)
    expect(response).to have_http_status(:forbidden)
    post "#{base_path}/#{link.id}/revoke", headers: tax_sign_in(preparer), as: :json
    expect(response).to have_http_status(:forbidden)

    expect(stored_links.map(&:status)).to eq(%w[invited])
    expect(tax_audit_entries.last(3).map { |entry| [ entry.outcome, entry.http_status, entry.reason ] }.uniq)
      .to eq([ [ "denied", 403, "Tax admin role required" ] ])
  end

  it "creates a single-use self invitation, returns the token once and stores only its digest" do
    invite!({ relationship: "self", invited_email: " Taxpayer.P304@Example.test " })
    expect(response).to have_http_status(:created), response.body
    expect(response.headers["Cache-Control"]).to eq("private, no-store")
    body = response.parsed_body
    token = body.fetch("invite_token")
    expect(token).to match(/\A[0-9a-f]{64}\z/)
    expect(body.fetch("invite_url")).to eq("https://harbor-tax.portal.portal-base.example.test/invite#token=#{token}")
    expect(body.fetch("link")).to include("status" => "invited", "relationship" => "self", "authorization_basis" => "self",
      "invited_email" => "taxpayer.p304@example.test", "invite_expired" => false, "invited_by_id" => tax_admin.id)
    expect(body.fetch("link")).not_to have_key("invite_token_digest")

    link = stored_links.sole
    expect(link.invite_token_digest).to eq(TaxClientAccountLink.digest_token(token))
    expect(link.invite_expires_at).to be_within(1.minute).of(14.days.from_now)
    lookup = TaxClientAccountLink.lookup_invite_by_digest(TaxClientAccountLink.digest_token(token))
    expect(lookup).to have_attributes(id: link.id, tax_client_id: client.id, invited_email: "taxpayer.p304@example.test")

    entry = tax_audit_entries.last
    expect(entry).to have_attributes(event_category: "mutation", outcome: "success", resource_id: link.id.to_s,
      tax_client_id: client.id, actor_user_id: tax_admin.id)
    expect(entry.metadata).to include("relationship" => "self", "basis" => "self", "invited" => true)
    expect(entry.metadata.to_json).not_to include(token, link.invite_token_digest, "taxpayer.p304")

    invite!({ relationship: "self", invited_email: "taxpayer.p304@example.test" })
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body["code"]).to eq("portal_invite_pending")
  end

  it "issues a self invitation on the client's staged migration link instead of adding another" do
    staged = as_tax_staff(organization) do
      TaxClientAccountLink.create!(organization: organization, tax_client: client, relationship: "self", status: "invited",
        authorization_basis: "self", invited_email: "legacy.login@example.test")
    end

    invite!({ relationship: "self", invited_email: "taxpayer.p304@example.test" })
    expect(response).to have_http_status(:created), response.body
    expect(response.parsed_body.dig("link", "id")).to eq(staged.id)
    links = stored_links
    expect(links.count { |link| link.relationship == "self" }).to eq(1)
    expect(links.find { |link| link.id == staged.id }).to have_attributes(status: "invited", invited_email: "taxpayer.p304@example.test",
      invited_by_id: tax_admin.id, invite_token_digest: match(/\A\h{64}\z/), invite_expires_at: be_present)

    # Once issued, it is a pending invitation like any other.
    invite!({ relationship: "self", invited_email: "taxpayer.p304@example.test" })
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body["code"]).to eq("portal_invite_pending")
  end

  it "requires the authorization basis and what each non-self basis needs" do
    invite!({ relationship: "spouse", invited_email: "spouse@example.test" })
    expect(response.parsed_body["code"]).to eq("authorization_basis_required")
    invite!({ relationship: "spouse", invited_email: "spouse@example.test", authorization_basis: "joint_return_spouse" })
    expect(response.parsed_body["code"]).to eq("authorization_basis_invalid")
    invite!({ relationship: "parent", invited_email: "rep@example.test", authorization_basis: "form_2848_poa" })
    expect(response.parsed_body["code"]).to eq("authority_document_required")
    invite!({ relationship: "parent", invited_email: "rep@example.test", authorization_basis: "entity_officer",
              authority_document_id: document.id })
    expect(response.parsed_body["code"]).to eq("authorization_basis_invalid")
    invite!({ relationship: "authorized_representative", invited_email: "helper@example.test",
              authorization_basis: "sec_7216_disclosure_consent" })
    expect(response.parsed_body["code"]).to eq("authorization_consent_required")
    invite!({ relationship: "self", invited_email: "not-an-email" })
    expect(response.parsed_body["code"]).to eq("portal_invite_invalid")
    expect(response).to have_http_status(:unprocessable_content)
    expect(stored_links).to be_empty
    expect(tax_audit_entries.last(6).map(&:outcome).uniq).to eq(%w[denied])

    invite!({ relationship: "authorized_representative", invited_email: "rep@example.test",
              authorization_basis: "form_2848_poa", authority_document_id: document.id, authorization_notes: "Form 2848 on file" })
    expect(response).to have_http_status(:created), response.body
    expect(response.parsed_body.fetch("link")).to include("authorization_basis" => "form_2848_poa",
      "authority_document_id" => document.id)

    consent = portal_consent!
    invite!({ relationship: "authorized_representative", invited_email: "helper@example.test",
              authorization_basis: "sec_7216_disclosure_consent", tax_return_consent_id: consent.id, expires_in_days: 3 })
    expect(response).to have_http_status(:created), response.body
    expect(response.parsed_body.fetch("link")).to include("tax_return_consent_id" => consent.id)
    expect(Time.iso8601(response.parsed_body.dig("link", "invite_expires_at"))).to be_within(1.minute).of(3.days.from_now)

    as_tax_staff(organization) { client.update!(filing_status: "married_filing_jointly") }
    invite!({ relationship: "spouse", invited_email: "spouse@example.test", authorization_basis: "joint_return_spouse" })
    expect(response).to have_http_status(:created), response.body
  end

  it "refuses new invitations while the client portal is off, but still lists and revokes links" do
    invite!({ relationship: "self", invited_email: "taxpayer@example.test" })
    link_id = response.parsed_body.dig("link", "id")
    TenantScope.as_system(reason: "Spec client portal switch off") do
      OrganizationModuleSwitch.where(organization: organization, key: OrganizationModuleSwitch::TAX_PRACTICE_CLIENT_PORTAL_KEY)
        .update_all(turned_off_at: Time.current, turned_off_by_id: tax_admin.id, off_reason: "Spec portal switch off")
    end

    invite!({ relationship: "self", invited_email: "second@example.test" })
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("tax_portal_disabled")
    expect(tax_audit_entries.last).to have_attributes(outcome: "denied", http_status: 403, reason: "org.tax_practice.client_portal is off")

    get base_path, headers: tax_sign_in(tax_admin)
    expect(response.parsed_body.fetch("links").pluck("id")).to eq([ link_id ])
    post "#{base_path}/#{link_id}/revoke", headers: tax_sign_in(tax_admin), as: :json
    expect(response).to have_http_status(:ok), response.body
  end

  it "refuses an archived client and another organization's client" do
    other_client = as_tax_staff(other_org) { TaxClient.create!(organization: other_org, first_name: "Other", last_name: "Taxpayer") }
    invite!({ relationship: "self", invited_email: "other@example.test" }, path: "/api/v1/tax_practice/clients/#{other_client.id}/portal_access")
    expect(response).to have_http_status(:not_found)

    as_tax_staff(organization) { client.archive!(tax_admin) }
    invite!({ relationship: "self", invited_email: "taxpayer@example.test" })
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["code"]).to eq("tax_client_archived")
    expect(stored_links).to be_empty
  end

  it "reports the firm's Tax email hold with no raw configuration or address" do
    invite!({ relationship: "self", invited_email: "taxpayer@example.test" })
    expect(response).to have_http_status(:created), response.body
    expect(response.parsed_body["email_hold"]).to eq("held" => true, "released" => false, "reason" => "env_unset")

    ENV[TaxPortal::EmailHold::ENV_KEY] = "#{other_org.id}, #{organization.id}"
    get base_path, headers: tax_sign_in(tax_admin)
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body["email_hold"]).to eq("held" => false, "released" => true, "reason" => "released")

    ENV[TaxPortal::EmailHold::ENV_KEY] = other_org.id.to_s
    get base_path, headers: tax_sign_in(tax_admin)
    expect(response.parsed_body["email_hold"]).to eq("held" => true, "released" => false, "reason" => "organization_not_released")
    expect(response.parsed_body["email_hold"].to_json).not_to include(other_org.id.to_s, "taxpayer@example.test")
  end

  it "lists every link without digests and revokes one at once" do
    invite!({ relationship: "self", invited_email: "taxpayer@example.test" })
    token = response.parsed_body.fetch("invite_token")
    link_id = response.parsed_body.dig("link", "id")

    get base_path, headers: tax_sign_in(tax_admin)
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("links").pluck("id", "status")).to eq([ [ link_id, "invited" ] ])
    expect(response.body).not_to include(token, TaxClientAccountLink.digest_token(token), "invite_token_digest")

    post "#{base_path}/#{link_id}/revoke", params: { reason: "Sent to the wrong address" }, headers: tax_sign_in(tax_admin), as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("link")).to include("status" => "revoked", "revoked_by_id" => tax_admin.id,
      "revocation_reason" => "Sent to the wrong address", "invite_expires_at" => nil)
    expect(stored_links.sole).to have_attributes(invite_token_digest: nil, revoked_by_id: tax_admin.id)
    expect(TaxClientAccountLink.lookup_invite_by_digest(TaxClientAccountLink.digest_token(token))).to be_nil

    post "#{base_path}/#{link_id}/revoke", headers: tax_sign_in(tax_admin), as: :json
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body["code"]).to eq("portal_link_already_revoked")

    other_client = as_tax_staff(organization) { TaxClient.create!(organization: organization, first_name: "Second", last_name: "Taxpayer") }
    post "/api/v1/tax_practice/clients/#{other_client.id}/portal_access/#{link_id}/revoke", headers: tax_sign_in(tax_admin), as: :json
    expect(response).to have_http_status(:not_found)
  end

  context "under the payroll_app runtime role with RLS enforced", :rls do
    include EnforcedRlsHelpers

    let(:connection) { ActiveRecord::Base.connection }

    it "invites, lists and revokes" do
      allow(RlsContextGuard).to receive(:mode).and_return("raise")
      enforce_as_runtime_role!

      invite!({ relationship: "authorized_representative", invited_email: "rep@example.test",
                authorization_basis: "form_8821", authority_document_id: document.id })
      expect(response).to have_http_status(:created), response.body
      link_id = response.parsed_body.dig("link", "id")

      get base_path, headers: tax_sign_in(tax_admin)
      expect(response.parsed_body.fetch("links").pluck("id")).to eq([ link_id ])

      post "#{base_path}/#{link_id}/revoke", headers: tax_sign_in(tax_admin), as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("link", "status")).to eq("revoked")
    end
  end
end
