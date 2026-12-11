# frozen_string_literal: true

require "rails_helper"

# p3.04 (#985): the acting-link authority matrix, without a database.
RSpec.describe TaxPortal::ActingLinkAuthority do
  let(:individual) { client(client_type: "individual", filing_status: "single") }
  let(:joint) { client(client_type: "individual", filing_status: "married_filing_jointly") }
  let(:business) { client(client_type: "business", filing_status: nil) }

  def client(client_type:, filing_status:)
    TaxClient.new(client_type: client_type, filing_status: filing_status)
  end

  def link(id:, relationship:, authorization_basis:)
    TaxClientAccountLink.new(id: id, relationship: relationship, authorization_basis: authorization_basis)
  end

  def authority(basis, client, relationship: nil)
    relationship ||= basis == "self" ? "self" : "authorized_representative"
    described_class.new(link: link(id: 1, relationship: relationship, authorization_basis: (basis unless basis == "self")),
      tax_client: client)
  end

  def consent(basis, client, client_wide:)
    authority(basis, client).consent_decision(client_wide: client_wide)
  end

  it "treats a self link with a blank basis as self" do
    expect(authority("self", individual).basis).to eq("self")
  end

  it "lets self sign or revoke every consent and refuses every view-only or representative basis" do
    expect(consent("self", individual, client_wide: true)).to be_allowed
    { "form_8821" => "portal_view_only_link", "sec_7216_disclosure_consent" => "portal_view_only_link",
      "form_2848_poa" => "portal_authority_insufficient" }.each do |basis, code|
      [ true, false ].each do |client_wide|
        decision = consent(basis, joint, client_wide: client_wide)
        expect(decision).not_to be_allowed
        expect(decision.code).to eq(code)
      end
    end
  end

  it "lets a joint return spouse act only on joint-year consents of a married_filing_jointly individual" do
    expect(consent("joint_return_spouse", joint, client_wide: false)).to be_allowed
    expect(consent("joint_return_spouse", joint, client_wide: true)).not_to be_allowed
    expect(consent("joint_return_spouse", individual, client_wide: false)).not_to be_allowed
    expect(consent("joint_return_spouse", client(client_type: "business", filing_status: "married_filing_jointly"),
      client_wide: false)).not_to be_allowed
  end

  it "lets an entity officer act only for a business client" do
    expect(consent("entity_officer", business, client_wide: true)).to be_allowed
    expect(consent("entity_officer", individual, client_wide: false)).not_to be_allowed
  end

  it "lets only self, or an entity officer of a business, manage links, and never revoke a self link" do
    expect(authority("self", individual).manage_links_decision).to be_allowed
    expect(authority("entity_officer", business).manage_links_decision).to be_allowed
    expect(authority("entity_officer", individual).manage_links_decision.code).to eq("portal_authority_insufficient")
    expect(authority("joint_return_spouse", joint).manage_links_decision.code).to eq("portal_authority_insufficient")
    expect(authority("form_2848_poa", joint).manage_links_decision.code).to eq("portal_authority_insufficient")
    expect(authority("form_8821", joint).manage_links_decision.code).to eq("portal_view_only_link")
    expect(authority("sec_7216_disclosure_consent", joint).manage_links_decision.code).to eq("portal_view_only_link")

    self_target = link(id: 2, relationship: "self", authorization_basis: nil)
    other_target = link(id: 3, relationship: "parent", authorization_basis: "form_8821")
    expect(authority("self", individual).link_revocation_decision(self_target).code).to eq("portal_self_link_admin_only")
    expect(authority("entity_officer", business).link_revocation_decision(self_target).code).to eq("portal_self_link_admin_only")
    expect(authority("self", individual).link_revocation_decision(other_target)).to be_allowed
    expect(authority("entity_officer", business).link_revocation_decision(link(id: 1, relationship: "business_owner",
      authorization_basis: "entity_officer")).code).to eq("portal_own_link_admin_only")
  end
end

RSpec.describe TaxPortal::ConsentService do
  let(:organization) { Organization.new(id: 1, name: "Sample Tax Firm") }
  let(:client) { TaxClient.new(client_type: "individual", first_name: "Sample", last_name: "Taxpayer") }
  let(:template) { TaxComplianceTemplate.builtin_default_for(organization: organization, template_key: "portal_third_party_access") }
  let(:granted_at) { Time.utc(2026, 12, 12, 15) }

  def render(**options)
    described_class.render(template, organization: organization, tax_client: client, signer_name: "Sample Taxpayer",
      granted_at: granted_at, expires_at: granted_at + 365.days, recipient_name: "Authorized Helper", **options)
  end

  it "fills every placeholder reproducibly from stored terms" do
    text = render(tax_year: 2026)
    expect(text).not_to match(/\{\{/)
    expect(text).to include("Sample Tax Firm", "Sample Taxpayer", "Authorized Helper", "tax year 2026",
      "/s/ Sample Taxpayer (signed electronically)", "December 12, 2026", "This consent expires on December 12, 2027.")
    expect(render(tax_year: 2026)).to eq(text)
    expect(render(tax_year: 2025)).not_to eq(text)
  end

  it "refuses a template with a placeholder the portal can't fill" do
    custom = TaxComplianceTemplate.new(template_key: "advisory_cross_service", body_text: "{{firm_name}} {{advisory_service_list}}")
    expect(described_class.render(custom, organization: organization, tax_client: client, signer_name: "X",
      granted_at: granted_at, expires_at: granted_at)).to be_nil
  end

  it "keys the signer IP hash and masks link emails" do
    expect(described_class.signer_ip_hash("192.0.2.1")).to match(/\A[0-9a-f]{64}\z/)
    expect(described_class.signer_ip_hash("192.0.2.1")).not_to eq(Digest::SHA256.hexdigest("192.0.2.1"))
    expect(TaxPortal::LinkManagementService.mask_email("someone@example.test")).to eq("s***e@example.test")
    expect(TaxPortal::LinkManagementService.mask_email("ab@example.test")).to eq("a@example.test")
    expect(TaxPortal::LinkManagementService.mask_email(nil)).to be_nil
  end
end
