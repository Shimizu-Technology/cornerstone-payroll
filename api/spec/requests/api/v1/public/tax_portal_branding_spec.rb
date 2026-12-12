# frozen_string_literal: true

require "rails_helper"

# p3.09 (#990): the branded Tax Client Portal shows the firm's name before
# sign-in. Only an active organization with org.tax_practice.client_portal on
# answers; every other host is the same empty 404.
RSpec.describe "Api::V1::Public::TaxPortalBranding", type: :request do
  let(:base_domain) { "portal-base.example.test" }
  let(:organization) { create(:organization, name: "Sample Tax Firm", portal_host_label: "sample-firm") }
  let(:path) { "/api/v1/public/tax_portal_branding" }

  around do |example|
    previous = ENV.fetch("TAX_PORTAL_BASE_DOMAIN", nil)
    ENV["TAX_PORTAL_BASE_DOMAIN"] = base_domain
    TaxPortalOriginRegistry.invalidate!
    example.run
  ensure
    previous.nil? ? ENV.delete("TAX_PORTAL_BASE_DOMAIN") : ENV["TAX_PORTAL_BASE_DOMAIN"] = previous
    TaxPortalOriginRegistry.invalidate!
  end

  before { RlsDatabase.reset_isolated_runtime_cache! }
  after { RlsDatabase.reset_isolated_runtime_cache! }

  def client_portal_on!(org = organization)
    TenantScope.as_system(reason: "Spec client portal switch") do
      OrganizationModuleSwitch.create!(organization: org, key: OrganizationModuleSwitch::TAX_PRACTICE_CLIENT_PORTAL_KEY,
        turned_on_at: Time.current)
    end
    TaxPortalOriginRegistry.invalidate!
  end

  it "names the firm for an open portal host, without a session, and is never cached" do
    client_portal_on!

    get path, params: { host: "sample-firm.portal.#{base_domain}" }

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to eq("name" => "Sample Tax Firm", "portal_host_label" => "sample-firm")
    expect(response.headers["Cache-Control"]).to include("no-store")
  end

  it "accepts the host in any letter case and with a trailing dot" do
    client_portal_on!

    get path, params: { host: "Sample-Firm.portal.#{base_domain}." }

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["name"]).to eq("Sample Tax Firm")
  end

  it "is a uniform empty 404 while the portal is off, for an unknown label, another domain, or no host" do
    organization

    [
      { host: "sample-firm.portal.#{base_domain}" },
      { host: "unknown-firm.portal.#{base_domain}" },
      { host: "sample-firm.portal.other.example.test" },
      { host: "sample-firm.#{base_domain}" },
      { host: "x" * 300 },
      {}
    ].each do |params|
      get path, params: params
      expect(response).to have_http_status(:not_found), "expected 404 for #{params.inspect}"
      expect(response.body).to be_empty
    end
  end

  it "stays dark for an inactive organization even with the switch on" do
    client_portal_on!
    TenantScope.as_system(reason: "Spec deactivate organization") { organization.update!(status: "inactive") }
    TaxPortalOriginRegistry.invalidate!

    get path, params: { host: "sample-firm.portal.#{base_domain}" }

    expect(response).to have_http_status(:not_found)
  end

  it "answers nothing when no portal base domain is configured" do
    client_portal_on!
    ENV.delete("TAX_PORTAL_BASE_DOMAIN")
    TaxPortalOriginRegistry.invalidate!

    get path, params: { host: "sample-firm.portal.#{base_domain}" }

    expect(response).to have_http_status(:not_found)
  end
  describe "from the portal page's own origin" do
    let(:portal_origin) { "https://sample-firm.portal.#{base_domain}" }
    let(:unknown_origin) { "https://unknown-firm.portal.#{base_domain}" }

    def branding(host:, origin:)
      get path, params: { host: host }, headers: { "Origin" => origin }
    end

    it "lets an open portal read its 200 without credentials" do
      client_portal_on!

      branding(host: "sample-firm.portal.#{base_domain}", origin: portal_origin)

      expect(response).to have_http_status(:ok)
      expect(response.headers["Access-Control-Allow-Origin"]).to eq(portal_origin)
      expect(response.headers["Access-Control-Allow-Credentials"]).to be_nil
    end

    it "lets a closed or unknown portal host read the same empty 404, never with credentials" do
      organization

      [
        [ "sample-firm.portal.#{base_domain}", portal_origin ],
        [ "unknown-firm.portal.#{base_domain}", unknown_origin ]
      ].each do |host, origin|
        branding(host: host, origin: origin)
        expect(response).to have_http_status(:not_found)
        expect(response.body).to be_empty
        expect(response.headers["Access-Control-Allow-Origin"]).to eq(origin)
        expect(response.headers["Access-Control-Allow-Credentials"]).to be_nil
        expect(response.headers["Vary"]).to include("Origin")
      end
    end

    it "gives a non-portal origin no CORS header" do
      organization

      [ "https://payroll.example.test", "https://sample-firm.portal.other.example.test", "https://xn--abc.portal.#{base_domain}" ].each do |origin|
        branding(host: "sample-firm.portal.#{base_domain}", origin: origin)
        expect(response).to have_http_status(:not_found)
        expect(response.headers["Access-Control-Allow-Origin"]).to be_nil, "unexpected CORS allow for #{origin}"
      end
    end

    it "fails closed with a readable 503 when Tax isolation isn't ready" do
      client_portal_on!
      allow(RlsDatabase).to receive(:verify_isolated_runtime!).and_raise(RlsDatabase::IsolatedRuntimeNotReadyError, "not ready")

      branding(host: "sample-firm.portal.#{base_domain}", origin: portal_origin)

      expect(response).to have_http_status(:service_unavailable)
      expect(response.parsed_body).to include("code" => "tax_isolation_unavailable")
      expect(response.parsed_body).not_to have_key("name")
      expect(response.headers["Cache-Control"]).to include("no-store")
      expect(response.headers["Access-Control-Allow-Origin"]).to eq(portal_origin)
      expect(response.headers["Access-Control-Allow-Credentials"]).to be_nil
    end
  end
end
