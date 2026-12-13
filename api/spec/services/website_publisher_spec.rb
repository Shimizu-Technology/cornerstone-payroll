# frozen_string_literal: true

require "rails_helper"
require "webmock/rspec"

# p3.08 (#989): the static host seam fails closed when unconfigured, and the
# Netlify adapter talks only to the ENV-configured API.
RSpec.describe WebsitePublisher do
  let(:ready_env) do
    {
      "WEBSITE_PUBLISHER" => "netlify",
      "NETLIFY_API_URL" => "https://cdn-api.example.test/api/v1",
      "NETLIFY_API_TOKEN" => "test-token",
      "NETLIFY_SITE_NAME_PREFIX" => "cp-",
      "TENANT_SITES_BASE_DOMAIN" => "sites-platform.example.test",
      "WEBSITE_PUBLIC_API_ORIGIN" => "https://forms-api.example.test"
    }
  end

  describe ".configuration_failure" do
    it "is ready only when the host, base domain, and API origin are all configured" do
      expect(described_class.configuration_failure(env: ready_env)).to be_nil
      expect(described_class.configuration_failure(env: ready_env.except("WEBSITE_PUBLISHER"))).to eq("No static website host is configured.")
      expect(described_class.configuration_failure(env: ready_env.merge("WEBSITE_PUBLISHER" => "ftp"))).to match(/isn't supported/)
      expect(described_class.configuration_failure(env: ready_env.except("NETLIFY_API_TOKEN"))).to match(/token/)
      expect(described_class.configuration_failure(env: ready_env.merge("NETLIFY_API_URL" => "http://cdn-api.example.test"))).to match(/API URL/)
      expect(described_class.configuration_failure(env: ready_env.except("TENANT_SITES_BASE_DOMAIN"))).to match(/base domain/)
      expect(described_class.configuration_failure(env: ready_env.merge("WEBSITE_PUBLIC_API_ORIGIN" => "https://forms-api.example.test/api"))).to match(/API origin/)
    end

    it "refuses the in-memory host outside development and test" do
      memory_env = ready_env.merge("WEBSITE_PUBLISHER" => "memory")
      expect(described_class.configuration_failure(env: memory_env)).to be_nil
      allow(Rails).to receive(:env).and_return(ActiveSupport::EnvironmentInquirer.new("production"))
      expect(described_class.configuration_failure(env: memory_env)).to match(/only runs in development and test/)
    end

    it "hands out an adapter that refuses every call when unconfigured" do
      adapter = described_class.adapter(env: {})
      expect(adapter).to be_a(WebsitePublisher::Unconfigured)
      %i[deploy restore unpublish attach_domain domain_ssl_status detach_domain].each do |call|
        expect { adapter.public_send(call, site_key: "x") }.to raise_error(WebsitePublisher::NotConfigured)
      end
    end
  end

  describe WebsitePublisher::Netlify do
    let(:api) { "https://cdn-api.example.test/api/v1" }
    let(:adapter) { described_class.new(env: ready_env, sleeper: ->(_) { }) }
    let(:site_json) { { id: "site-1", name: "cp-harbor-tax", custom_domain: "harbor-tax.sites.sites-platform.example.test", domain_aliases: [] } }

    before do
      stub_request(:get, "#{api}/sites?filter=all&name=cp-harbor-tax").to_return(status: 200, body: [ site_json ].to_json)
    end

    it "uploads only the files the host asks for and waits for an atomic ready deploy" do
      files = { "/index.html" => "<h1>Hi</h1>", "/robots.txt" => "User-agent: *\n" }
      index_sha = Digest::SHA1.hexdigest(files["/index.html"])
      create = stub_request(:post, "#{api}/sites/site-1/deploys")
        .with(body: { files: files.transform_values { |body| Digest::SHA1.hexdigest(body) } }.to_json)
        .to_return(status: 200, body: { id: "dep-1", required: [ index_sha ] }.to_json)
      upload = stub_request(:put, "#{api}/deploys/dep-1/files/index.html")
        .with(body: "<h1>Hi</h1>", headers: { "Authorization" => "Bearer test-token", "Content-Type" => "application/octet-stream" })
        .to_return(status: 200, body: "{}")
      stub_request(:get, "#{api}/deploys/dep-1")
        .to_return({ status: 200, body: { state: "processing" }.to_json }, { status: 200, body: { state: "ready", deploy_ssl_url: "https://dep-1.preview.example.test" }.to_json })

      deploy = adapter.deploy(site_key: "harbor-tax", primary_host: "harbor-tax.sites.sites-platform.example.test", files: files)
      expect(deploy).to eq(WebsitePublisher::Deploy.new(deploy_id: "dep-1", deploy_url: "https://dep-1.preview.example.test"))
      expect(create).to have_been_requested.once
      expect(upload).to have_been_requested.once
      expect(a_request(:put, "#{api}/deploys/dep-1/files/robots.txt")).not_to have_been_made
    end

    it "restores an earlier deploy, and unpublishes idempotently" do
      stub_request(:post, "#{api}/sites/site-1/deploys/dep-0/restore").to_return(status: 200, body: { id: "dep-0" }.to_json)
      expect(adapter.restore(site_key: "harbor-tax", deploy_id: "dep-0").deploy_id).to eq("dep-0")

      stub_request(:delete, "#{api}/sites/site-1").to_return(status: 404, body: "{}")
      expect(adapter.unpublish(site_key: "harbor-tax")).to be(true)
    end

    it "attaches a custom domain alias and reports SSL only once the certificate covers it" do
      patch = stub_request(:patch, "#{api}/sites/site-1").with(body: { domain_aliases: [ "www.harbor-tax.example.test" ] }.to_json)
        .to_return(status: 200, body: "{}")
      stub_request(:post, "#{api}/sites/site-1/ssl").to_return(status: 422, body: "{}")
      stub_request(:get, "#{api}/sites/site-1/ssl").to_return(status: 200, body: { state: "pending", domains: [] }.to_json)
      expect(adapter.attach_domain(site_key: "harbor-tax", primary_host: "harbor-tax.sites.sites-platform.example.test",
        hostname: "www.harbor-tax.example.test")).to eq(:pending)
      expect(patch).to have_been_requested
    end

    it "scopes sites to the configured team, escapes IDs, and never shows its token" do
      team = described_class.new(env: ready_env.merge("NETLIFY_ACCOUNT_SLUG" => "our-team"), sleeper: ->(_) { })
      odd_site = site_json.merge(id: "site/../x")
      listed = stub_request(:get, "#{api}/our-team/sites?filter=all&name=cp-harbor-tax").to_return(status: 200, body: [ odd_site ].to_json)
      deleted = stub_request(:delete, "#{api}/sites/site%2F..%2Fx").to_return(status: 200, body: "{}")
      expect(team.unpublish(site_key: "harbor-tax")).to be(true)
      expect(listed).to have_been_requested
      expect(deleted).to have_been_requested
      expect(team.inspect).not_to include("test-token")
    end

    it "rejects an API URL with a query or fragment and unsafe bundle paths" do
      expect(described_class.configuration_failure(env: ready_env.merge("NETLIFY_API_URL" => "#{api}?x=1"))).to match(/API URL/)
      expect(described_class.configuration_failure(env: ready_env.merge("NETLIFY_API_URL" => "#{api}#frag"))).to match(/API URL/)
      expect(described_class.configuration_failure(env: ready_env.merge("NETLIFY_API_URL" => "#{api}?"))).to match(/API URL/)
      expect(described_class.configuration_failure(env: ready_env.merge("NETLIFY_API_URL" => "#{api}#"))).to match(/API URL/)
      expect { adapter.deploy(site_key: "harbor-tax", primary_host: "harbor-tax.sites.sites-platform.example.test", files: { "/../escape.html" => "x" }) }
        .to raise_error(WebsitePublisher::DeployFailed, /unsafe file path/)
    end

    it "shortens long site names deterministically instead of failing" do
      label = "a" * 63
      first = adapter.send(:site_name, label)
      expect(first.length).to be <= described_class::SITE_NAME_MAX
      expect(adapter.send(:site_name, label)).to eq(first)
      expect(adapter.send(:site_name, "#{'a' * 62}b")).not_to eq(first)
    end

    it "matches certificate domains regardless of case or trailing dot" do
      stub_request(:get, "#{api}/sites?filter=all&name=cp-harbor-tax")
        .to_return(status: 200, body: [ site_json.merge(domain_aliases: [ "www.harbor-tax.example.test" ]) ].to_json)
      stub_request(:get, "#{api}/sites/site-1/ssl").to_return(status: 200, body: { state: "issued", domains: [ "WWW.Harbor-Tax.Example.Test." ] }.to_json)
      expect(adapter.domain_ssl_status(site_key: "harbor-tax", hostname: "www.harbor-tax.example.test")).to eq(:active)
    end

    it "treats rate limits and server errors as transient" do
      stub_request(:delete, "#{api}/sites/site-1").to_return(status: 503, body: "{}")
      expect { adapter.unpublish(site_key: "harbor-tax") }.to raise_error(WebsitePublisher::Transient)
    end
  end
end
