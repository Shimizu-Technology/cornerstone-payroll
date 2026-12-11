# frozen_string_literal: true

require "rails_helper"

# p3.07 (#988): proves public Website form ingestion under the real non-owner
# payroll_app role. A published site or verified custom domain takes the
# INSERT, the stored text is already redacted, an anonymous caller reads back
# zero rows, other scopes see nothing, and the endpoint fails closed when the
# site is unpublished or the isolated runtime isn't ready.
RSpec.describe "Public Website forms under enforced RLS", :rls, type: :request do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let(:base_domain) { "sites-platform.example.test" }
  let(:path) { "/api/v1/public/website_forms" }
  let!(:org_a) { create(:organization, name: "Harbor Tax Office", slug: "harbor-#{SecureRandom.hex(3)}") }
  let!(:org_b) { create(:organization, name: "Lagoon Tax Office", slug: "lagoon-#{SecureRandom.hex(3)}") }
  let!(:primary_a) { create(:company, organization: org_a, name: "Harbor Primary") }
  let!(:company_a1) { create(:company, organization: org_a, name: "Reef Bakery Synthetic") }
  let!(:super_admin) { create(:user, organization: org_a, company: primary_a, role: :super_admin) }

  around do |example|
    previous = ENV.fetch("TENANT_SITES_BASE_DOMAIN", nil)
    ENV["TENANT_SITES_BASE_DOMAIN"] = base_domain
    example.run
  ensure
    previous.nil? ? ENV.delete("TENANT_SITES_BASE_DOMAIN") : ENV["TENANT_SITES_BASE_DOMAIN"] = previous
  end

  before do
    org_a.update!(primary_company: primary_a)
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    RlsDatabase.reset_isolated_runtime_cache!
    TenantScope.as_system(reason: "Turn on Website publishing for the spec") do
      [ org_a, org_b ].each do |organization|
        OrganizationModuleSwitch.create!(
          organization: organization, key: OrganizationModuleSwitch::WEBSITE_PUBLISHING_KEY,
          turned_on_at: Time.current, checks: {}
        )
      end
    end
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  def publish_sites!
    org_site = TenantScope.with_website_org(org_a.id) do
      site = TenantSite.create!(
        organization: org_a, site_host_label: "harbor-tax", template_key: "accounting_tax_firm",
        status: "published", first_published_at: Time.current
      )
      site.domains.create!(hostname: "harbor-tax.example.test", dns_status: "pending", ssl_status: "pending")
        .update!(dns_status: "verified", ssl_status: "active", verified_at: Time.current)
      site
    end
    other_site = TenantScope.with_website_org(org_b.id) do
      TenantSite.create!(
        organization: org_b, site_host_label: "lagoon-tax", template_key: "accounting_tax_firm",
        status: "published", first_published_at: Time.current
      )
    end
    company_site = TenantScope.with_website_company(org_a.id, company_a1.id) do
      TenantSite.create!(
        organization: org_a, company: company_a1, site_host_label: "reef-bakery", template_key: "employer_business",
        status: "draft"
      )
    end
    [ org_site, other_site, company_site ]
  end

  def submit(origin, **params)
    post path, params: { form_kind: "contact", name: "Dana Synthetic", email: "dana@example.test", **params }.to_json,
      headers: { "CONTENT_TYPE" => "application/json", "Origin" => origin }
  end

  it "stores redacted public submissions INSERT-only for a published site and its verified domain, with zero anonymous reads" do
    enforce_as_runtime_role!
    org_site, other_site, = publish_sites!

    submit("https://harbor-tax.sites.#{base_domain}", message: "SSN 123-45-6789, account 4455667788, routing 021000021")
    expect(response).to have_http_status(:created), response.body
    expect(response.parsed_body).to include("sensitive_data_removed" => true)
    expect(connection.select_value("SELECT current_user")).to eq("payroll_app")

    submit("https://harbor-tax.example.test", form_kind: "business_tax_inquiry", business_name: "Kai Charters LLC",
      message: "Please call about our return.")
    expect(response).to have_http_status(:created), response.body

    # The anonymous public scope can insert but never read, count, or change anything.
    TenantScope.with_website_public_write(org_site.id) do
      expect(WebsiteFormSubmission.count).to eq(0)
      expect(WebsiteFormSubmission.update_all(status: "resolved")).to eq(0)
      expect(WebsiteFormSubmission.delete_all).to eq(0)
      expect(TenantSite.count).to eq(0)
      expect(WebsiteAuditLog.count).to eq(0)
    end

    TenantScope.with_website_org(org_a.id) do
      submissions = WebsiteFormSubmission.newest_first.to_a
      expect(submissions.map(&:form_kind)).to eq(%w[business_tax_inquiry contact])
      expect(submissions.map(&:source_hostname)).to eq([ "harbor-tax.example.test", "harbor-tax.sites.#{base_domain}" ])
      contact = submissions.last
      expect(contact.redacted_sensitive_patterns).to be(true)
      expect(contact.payload.fetch("message")).to eq("SSN [REDACTED], account [REDACTED], routing [REDACTED]")
      expect(WebsiteAuditLog.where(action: "website_form_submission#create", actor_type: "public").count).to eq(2)
    end

    # Neither the firm's client company nor another organization sees the leads.
    TenantScope.with_website_company(org_a.id, company_a1.id) { expect(WebsiteFormSubmission.count).to eq(0) }
    TenantScope.with_website_org(org_b.id) { expect(WebsiteFormSubmission.count).to eq(0) }
    TenantScope.with_website_public_write(other_site.id) { expect(WebsiteFormSubmission.count).to eq(0) }
  end

  it "fails closed for an unpublished or draft site and when the isolated runtime isn't ready" do
    enforce_as_runtime_role!
    org_site, = publish_sites!

    submit("https://reef-bakery.sites.#{base_domain}", message: "Draft company site")
    expect(response).to have_http_status(:not_found)

    TenantScope.with_website_org(org_a.id) { org_site.update!(status: "unpublished") }
    submit("https://harbor-tax.sites.#{base_domain}", message: "Unpublished")
    expect(response).to have_http_status(:not_found)
    submit("https://harbor-tax.example.test", message: "Unpublished custom domain")
    expect(response).to have_http_status(:not_found)

    TenantScope.with_website_org(org_a.id) { org_site.update!(status: "published") }
    allow(RlsDatabase).to receive(:verify_isolated_runtime!).and_raise(RlsDatabase::IsolatedRuntimeNotReadyError, "not ready")
    submit("https://harbor-tax.sites.#{base_domain}", message: "Runtime down")
    expect(response).to have_http_status(:service_unavailable)
    expect(response.parsed_body.fetch("code")).to eq("website_forms_unavailable")

    TenantScope.with_website_org(org_a.id) { expect(WebsiteFormSubmission.count).to eq(0) }
    TenantScope.with_website_company(org_a.id, company_a1.id) { expect(WebsiteFormSubmission.count).to eq(0) }
  end
end
