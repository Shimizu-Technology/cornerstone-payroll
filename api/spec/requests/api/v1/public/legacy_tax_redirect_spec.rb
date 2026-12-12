# frozen_string_literal: true

require "rails_helper"

# p4.06 (#998): the public legacy Tax URL redirector. Every answer is a 302 to
# the Payroll staff app or the firm's live Tax Client Portal, built from a
# fixed path; an unknown, non-numeric or other-firm legacy ID gets the same
# answer as any miss; and nothing it reads can steer the redirect to another
# host.
RSpec.describe "Api::V1::Public::LegacyTaxRedirects", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:path) { "/api/v1/public/legacy_tax_redirect" }
  let(:sites_domain) { "sites-redirect.example.test" }
  let(:portal_domain) { "portal-redirect.example.test" }
  let(:staff_origin) { "https://payroll-staff.example.test" }
  let(:portal_origin) { "https://redirect-firm.portal.#{portal_domain}" }
  let(:host) { "redirect-firm.sites.#{sites_domain}" }
  let!(:firm) { create(:organization, portal_host_label: "redirect-firm") }
  let!(:other_firm) { create(:organization) }

  around do |example|
    env = { "TENANT_SITES_BASE_DOMAIN" => sites_domain, "TAX_PORTAL_BASE_DOMAIN" => portal_domain, "FRONTEND_URL" => staff_origin }
    previous = env.keys.index_with { |key| ENV.fetch(key, nil) }
    env.each { |key, value| ENV[key] = value }
    TaxPortalOriginRegistry.invalidate!
    example.run
  ensure
    previous.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
    TaxPortalOriginRegistry.invalidate!
  end

  before do
    RlsDatabase.reset_isolated_runtime_cache!
    TenantScope.as_system(reason: "Turn on Website publishing and the client portal") do
      [ OrganizationModuleSwitch::WEBSITE_PUBLISHING_KEY, OrganizationModuleSwitch::TAX_PRACTICE_CLIENT_PORTAL_KEY ].each do |key|
        OrganizationModuleSwitch.create!(organization: firm, key: key, turned_on_at: Time.current, checks: {})
      end
      OrganizationModuleSwitch.create!(organization: other_firm, key: OrganizationModuleSwitch::WEBSITE_PUBLISHING_KEY,
        turned_on_at: Time.current, checks: {})
    end
    [ [ firm, "redirect-firm" ], [ other_firm, "other-redirect-firm" ] ].each do |organization, label|
      TenantScope.with_website_org(organization.id) do
        TenantSite.create!(organization: organization, site_host_label: label, template_key: "accounting_tax_firm",
          status: "published", first_published_at: Time.current)
      end
    end
    TenantScope.as_tax_system(reason: "Seed crosswalk entries", actor: "spec") do
      LegacyTaxIdMapping.create!(organization: firm, entity_type: "tax_client", legacy_id: 41, native_id: 9001)
      LegacyTaxIdMapping.create!(organization: firm, entity_type: "tax_return", legacy_id: 52, native_id: 9002)
      LegacyTaxIdMapping.create!(organization: other_firm, entity_type: "tax_client", legacy_id: 63, native_id: 9003)
      LegacyTaxIdMapping.create!(organization: other_firm, entity_type: "tax_return", legacy_id: 63, native_id: 9004)
    end
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  def follow(params)
    get path, params: params
    expect(response).to have_http_status(:found)
    expect(response.headers["Cache-Control"]).to eq("private, no-store")
    expect(response.headers["Referrer-Policy"]).to eq("no-referrer")
    response.headers["Location"]
  end

  it "sends a legacy client or return page to its migrated Payroll page" do
    expect(follow(kind: "admin_client", host: host, legacy_id: "41")).to eq("#{staff_origin}/tax/clients/9001")
    expect(follow(kind: "admin_return", host: host, legacy_id: "52")).to eq("#{staff_origin}/tax/returns/9002")
    expect(follow(kind: "admin_client", host: host.upcase, legacy_id: "41")).to eq("#{staff_origin}/tax/clients/9001")
  end

  it "sends a legacy portal return to the firm's branded Tax Client Portal" do
    expect(follow(kind: "portal_return", host: host, legacy_id: "52")).to eq("#{portal_origin}/returns/9002")
    expect(follow(kind: "portal_return", host: host, legacy_id: "999")).to eq("#{portal_origin}/returns")
  end

  it "gives an unknown, other-firm, malformed or missing ID the same 302 as any miss" do
    misses = [ "63", "999", "0", "-41", "41abc", "4 1", "0041", "1" * 19, "%34%31", "", nil ]
    clients = misses.map { |legacy_id| follow({ kind: "admin_client", host: host, legacy_id: legacy_id }.compact) }
    returns = misses.map { |legacy_id| follow({ kind: "admin_return", host: host, legacy_id: legacy_id }.compact) }
    portal = misses.map { |legacy_id| follow({ kind: "portal_return", host: host, legacy_id: legacy_id }.compact) }

    expect(clients.uniq).to eq([ "#{staff_origin}/tax/clients" ])
    expect(returns.uniq).to eq([ "#{staff_origin}/tax/returns" ])
    expect(portal.uniq).to eq([ "#{portal_origin}/returns" ])
    # The other firm's own host still finds its own crosswalk entry.
    expect(follow(kind: "admin_client", host: "other-redirect-firm.sites.#{sites_domain}", legacy_id: "63"))
      .to eq("#{staff_origin}/tax/clients/9003")
  end

  it "falls back to the list page for an unknown or unpublished host and finds no portal for it" do
    expect(follow(kind: "admin_client", host: "unknown.sites.#{sites_domain}", legacy_id: "41")).to eq("#{staff_origin}/tax/clients")
    expect(follow(kind: "admin_return", legacy_id: "52")).to eq("#{staff_origin}/tax/returns")

    get path, params: { kind: "portal_return", host: "unknown.sites.#{sites_domain}", legacy_id: "52" }
    expect(response).to have_http_status(:not_found)
    expect(response.headers["Location"]).to be_nil
    expect(response.headers["Cache-Control"]).to eq("private, no-store")
  end

  it "treats a host with a NUL or control character as an unknown host, never a server error" do
    [ "a\u0000b.example.test", "redirect-firm.sites.#{sites_domain}\u0000", "a\nb.example.test", "a\u007fb.example.test" ].each do |bad|
      get path, params: { kind: "portal_return", host: bad, legacy_id: "52" }
      expect(response).to have_http_status(:not_found), bad.inspect

      expect(follow(kind: "admin_client", host: bad, legacy_id: "41")).to eq("#{staff_origin}/tax/clients")
    end
    get "#{path}?kind=portal_return&host=a%00b.example.test&legacy_id=52"
    expect(response).to have_http_status(:not_found)
  end

  it "has no portal destination once the firm's client portal is off" do
    TenantScope.as_system(reason: "Turn the client portal off") do
      OrganizationModuleSwitch.where(organization: firm, key: OrganizationModuleSwitch::TAX_PRACTICE_CLIENT_PORTAL_KEY)
        .update_all(turned_off_at: Time.current, off_reason: "Spec turn off")
    end
    TaxPortalOriginRegistry.invalidate!

    get path, params: { kind: "portal_return", host: host, legacy_id: "52" }
    expect(response).to have_http_status(:not_found)
  end

  describe "staff sign-in" do
    it "translates a legacy return_to or redirect_url through the crosswalk" do
      expect(follow(kind: "staff_sign_in", host: host, return_to: "/admin/returns/52")).to eq("#{staff_origin}/tax/returns/9002")
      expect(follow(kind: "staff_sign_in", host: host, redirect_url: "/admin/clients/41/")).to eq("#{staff_origin}/tax/clients/9001")
      expect(follow(kind: "staff_sign_in", host: host, return_to: "/admin/clients/63")).to eq("#{staff_origin}/tax/clients")
      expect(follow(kind: "staff_sign_in", host: host, return_to: "/admin/returns/abc")).to eq("#{staff_origin}/tax/returns")
      expect(follow(kind: "staff_sign_in", host: host, return_to: "/admin/returns/52?tab=docs#top")).to eq("#{staff_origin}/tax/returns/9002")
    end

    it "maps every legacy staff page and sends anything else to Tax home" do
      {
        "/admin" => "/tax", "/admin/" => "/tax", "/admin/operations" => "/tax/operations", "/admin/tasks" => "/tax/daily-tasks",
        "/admin/activity" => "/tax/audit-logs", "/admin/settings" => "/tax/settings", "/admin/users" => "/tax/settings",
        "/admin/time" => "/tax", "/admin/schedule" => "/tax", "/admin/clients" => "/tax/clients", "/admin/returns" => "/tax/returns",
        "/portal/returns" => "/tax", "/tax/clients/1" => "/tax", "/" => "/tax"
      }.each do |legacy, payroll|
        expect(follow(kind: "staff_sign_in", host: host, return_to: legacy)).to eq("#{staff_origin}#{payroll}"), legacy
      end
      expect(follow(kind: "staff_sign_in")).to eq("#{staff_origin}/tax")
      expect(follow(kind: "staff_sign_in", return_to: "/admin/clients/41")).to eq("#{staff_origin}/tax/clients")
      expect(follow({})).to eq("#{staff_origin}/tax")
      expect(follow(kind: "something_else", return_to: "/admin/settings")).to eq("#{staff_origin}/tax/settings")
    end

    it "never leaves the staff app origin, whatever the request names" do
      attacks = [
        "https://evil.example.test/", "http://evil.example.test", "//evil.example.test", "///evil.example.test",
        "/\\evil.example.test", "\\\\evil.example.test", "javascript:alert(1)", "data:text/html,hi", " /admin",
        "/admin\r\nLocation: https://evil.example.test", "/admin\tx", "/%2F%2Fevil.example.test", "/admin/clients/41@evil.example.test",
        "https:evil.example.test", "x" * 600
      ]
      attacks.each do |value|
        [ { return_to: value }, { redirect_url: value } ].each do |param|
          location = follow({ kind: "staff_sign_in", host: host }.merge(param))
          uri = URI.parse(location)
          expect([ uri.scheme, uri.host ]).to eq([ "https", "payroll-staff.example.test" ]), value
          expect(location).to start_with("#{staff_origin}/tax"), value
        end
      end
      expect(follow(kind: "admin_client", host: "evil.example.test", legacy_id: "41")).to eq("#{staff_origin}/tax/clients")
      expect(follow(kind: "staff_sign_in", host: host, return_to: [ "/admin/settings" ])).to eq("#{staff_origin}/tax")
    end
  end

  it "fails closed with 503 when the isolated runtime isn't ready" do
    allow(RlsDatabase).to receive(:verify_isolated_runtime!).and_raise(RlsDatabase::IsolatedRuntimeNotReadyError, "broken")

    get path, params: { kind: "admin_client", host: host, legacy_id: "41" }

    expect(response).to have_http_status(:service_unavailable)
    expect(response.headers["Location"]).to be_nil
    expect(response.parsed_body).to include("code" => "legacy_tax_redirect_unavailable")
    expect(response.headers["Cache-Control"]).to eq("private, no-store")
  end

  it "fails closed with 503 when the staff app origin isn't a plain https:// origin" do
    [ nil, "", "http://payroll-staff.example.test", "https://payroll-staff.example.test/app", "https://user@payroll-staff.example.test",
      "javascript:alert(1)" ].each do |value|
      value.nil? ? ENV.delete("FRONTEND_URL") : ENV["FRONTEND_URL"] = value

      get path, params: { kind: "staff_sign_in", return_to: "/admin" }

      expect(response).to have_http_status(:service_unavailable), value.inspect
      expect(response.headers["Location"]).to be_nil
    end
  end

  it "rate limits each IP" do
    previously_enabled = Rack::Attack.enabled
    Rack::Attack.enabled = true
    Rack::Attack.cache.store.clear if Rack::Attack.cache.store.respond_to?(:clear)
    limit = Rack::Attack.throttles.fetch("legacy_tax_redirect/ip").limit
    address = { "REMOTE_ADDR" => "203.0.113.61" }

    freeze_time do
      limit.times do
        get path, params: { kind: "admin_client", host: host, legacy_id: "41" }, env: address
        expect(response).to have_http_status(:found)
      end
      get path, params: { kind: "admin_client", host: host, legacy_id: "41" }, env: address
    end

    expect(response).to have_http_status(:too_many_requests)
    expect(response.headers["Location"]).to be_nil
  ensure
    Rack::Attack.enabled = previously_enabled
    Rack::Attack.reset!
  end
end
