# frozen_string_literal: true

require "rails_helper"

RSpec.describe TaxPortalOriginRegistry do
  let(:base_domain) { "portal-base.example.test" }
  let(:organization) { create(:organization, name: "Summit Tax", portal_host_label: "summit-tax") }
  let(:company) { create(:company, organization: organization) }
  let(:org_admin) { create(:user, organization: organization, company: company, role: :org_admin) }

  before do
    described_class.invalidate!
  end

  def activate_client_portal!(org = organization)
    OrganizationModuleSwitch.create!(
      organization: org,
      key: OrganizationModuleSwitch::TAX_PRACTICE_CLIENT_PORTAL_KEY,
      turned_on_at: Time.current,
      turned_on_by: org_admin
    )
  end

  it "adds portal and sites to TenantSubdomainRegistry::RESERVED_SLUGS" do
    expect(TenantSubdomainRegistry::RESERVED_SLUGS).to include("portal", "sites")
  end

  it "remains completely inert when TAX_PORTAL_BASE_DOMAIN is unset or malformed" do
    [ {}, { "TAX_PORTAL_BASE_DOMAIN" => "" }, { "TAX_PORTAL_BASE_DOMAIN" => "https://bad.example.test" }, { "TAX_PORTAL_BASE_DOMAIN" => "singlelabel" } ].each do |env|
      expect(described_class.configured?(env: env)).to be(false)
      expect(described_class.base_domain(env: env)).to be_nil
      expect(described_class.portal_host("summit-tax", env: env)).to be_nil
      expect(described_class.portal_origin("summit-tax", env: env)).to be_nil
      expect(described_class.portal_origin?("https://summit-tax.portal.example.test", env: env)).to be(false)
      expect(described_class.allowed_origin?("https://summit-tax.portal.example.test", env: env)).to be(false)
    end
  end

  it "resolves configured portal origins and supports DEPLOYMENT_ENV=local *.localhost:<port>" do
    env = { "TAX_PORTAL_BASE_DOMAIN" => base_domain }
    expect(described_class.portal_host("summit-tax", env: env)).to eq("summit-tax.portal.#{base_domain}")
    expect(described_class.portal_origin("summit-tax", env: env)).to eq("https://summit-tax.portal.#{base_domain}")
    expect(described_class.portal_origin?("https://summit-tax.portal.#{base_domain}", env: env)).to be(true)
    expect(described_class.portal_origin?("http://SUMMIT-TAX.portal.#{base_domain}:8443", env: env)).to be(true)
    expect(described_class.portal_origin?("https://payroll.#{base_domain}", env: env)).to be(false)

    local_env = {
      "DEPLOYMENT_ENV" => "local",
      "LOCAL_HTTPS_PORT" => "8443",
      "TAX_PORTAL_BASE_DOMAIN" => "cornerstone.localhost"
    }
    expect(described_class.portal_origin("summit-tax", env: local_env))
      .to eq("https://summit-tax.portal.cornerstone.localhost:8443")
    expect(described_class.portal_origin?("https://summit-tax.portal.cornerstone.localhost:8443", env: local_env))
      .to be(true)
  end

  it "allows an origin only while the organization is active and org.tax_practice.client_portal is open" do
    env = { "TAX_PORTAL_BASE_DOMAIN" => base_domain }
    origin = "https://summit-tax.portal.#{base_domain}"

    expect(described_class.allowed_origin?(origin, env: env)).to be(false)

    switch = activate_client_portal!
    expect(described_class.allowed_origin?(origin, env: env)).to be(true)
    expect(described_class.enabled_origin_organization_id(origin, env: env)).to eq(organization.id)

    # Malformed variants remain refused even while active.
    expect(described_class.allowed_origin?("http://summit-tax.portal.#{base_domain}", env: env)).to be(false)
    expect(described_class.allowed_origin?("https://SUMMIT-TAX.portal.#{base_domain}", env: env)).to be(false)
    expect(described_class.allowed_origin?("https://summit-tax.portal.#{base_domain}:8443", env: env)).to be(false)

    # Turning the switch off invalidates the cache immediately.
    switch.update!(turned_off_at: Time.current, turned_off_by: org_admin, off_reason: "Disabled")
    expect(described_class.allowed_origin?(origin, env: env)).to be(false)

    # Re-activating and deactivating the organization also revokes the origin immediately.
    activate_client_portal!
    expect(described_class.allowed_origin?(origin, env: env)).to be(true)
    organization.update!(status: "inactive")
    expect(described_class.allowed_origin?(origin, env: env)).to be(false)
  end

  describe "ClerkTokenVerifier dynamic azp authorization" do
    let(:rsa_key) { OpenSSL::PKey::RSA.generate(2048) }
    let(:jwk) { JWT::JWK.new(rsa_key) }
    let(:issuer) { "https://clerk.example.test" }
    let(:payroll_origin) { "https://payroll.example.test" }
    let(:portal_origin) { "https://summit-tax.portal.#{base_domain}" }
    let(:http_get) { ->(_uri) { [ 200, { "keys" => [ jwk.export.deep_stringify_keys ] } ] } }

    def encode(azp:)
      JWT.encode(
        { sub: "user_portal_azp", iss: issuer, azp: azp, exp: 5.minutes.from_now.to_i },
        rsa_key,
        "RS256",
        kid: jwk.kid
      )
    end

    def build_verifier(env)
      ClerkTokenVerifier.new(env: env, cache: ActiveSupport::Cache::MemoryStore.new, http_get: http_get)
    end

    it "authorizes active portal origins alongside CLERK_AUTHORIZED_PARTIES and rejects inactive or unconfigured ones" do
      base_env = {
        "CLERK_ISSUER" => issuer,
        "CLERK_AUTHORIZED_PARTIES" => payroll_origin,
        "TAX_PORTAL_BASE_DOMAIN" => base_domain
      }
      verifier = build_verifier(base_env)

      # Static Payroll origin passes.
      expect(verifier.verify(encode(azp: payroll_origin))).to include("azp" => payroll_origin)

      # Portal origin is refused while org.tax_practice.client_portal is OFF.
      expect(verifier.verify(encode(azp: portal_origin))).to be_nil

      # Activating org.tax_practice.client_portal allows that org's portal origin dynamically.
      activate_client_portal!
      expect(verifier.verify(encode(azp: portal_origin))).to include("azp" => portal_origin)

      # Unknown portal labels and malformed portal origins are refused.
      expect(verifier.verify(encode(azp: "https://unknown.portal.#{base_domain}"))).to be_nil
      expect(verifier.verify(encode(azp: "http://summit-tax.portal.#{base_domain}"))).to be_nil

      # Without CLERK_AUTHORIZED_PARTIES configured, portal origins are refused fail-closed.
      unconfigured_verifier = build_verifier("CLERK_ISSUER" => issuer, "TAX_PORTAL_BASE_DOMAIN" => base_domain)
      expect(unconfigured_verifier.verify(encode(azp: portal_origin))).to be_nil
    end
  end
end
