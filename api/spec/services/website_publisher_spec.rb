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

    it "requires a site name prefix that can't collide with a bare tenant label" do
      expect(described_class.configuration_failure(env: ready_env.except("NETLIFY_SITE_NAME_PREFIX"))).to eq("The Netlify site name prefix isn't configured.")
      expect(described_class.configuration_failure(env: ready_env.merge("NETLIFY_SITE_NAME_PREFIX" => "  "))).to eq("The Netlify site name prefix isn't configured.")
      # Uppercase, a Kelvin sign that downcases to "k", and non-ASCII digits are refused as given, never folded.
      [ "-cp-", "cp_", "cp.", "c p-", "a#{'b' * 20}", "ABC-", "Test-Sites-", "\u212A-", "\u0661\u0662-", "caf\u00e9-" ].each do |prefix|
        expect(described_class.configuration_failure(env: ready_env.merge("NETLIFY_SITE_NAME_PREFIX" => prefix)))
          .to match(/must start with a lowercase letter or digit/), prefix
      end
      expect(described_class.configuration_failure(env: ready_env.merge("NETLIFY_SITE_NAME_PREFIX" => " test-sites- "))).to be_nil
      expect(described_class.configuration_failure(env: ready_env.merge("NETLIFY_SITE_NAME_PREFIX" => "a#{'b' * 19}"))).to be_nil
      expect(described_class.adapter(env: ready_env.except("NETLIFY_SITE_NAME_PREFIX"))).to be_a(WebsitePublisher::Unconfigured)
      expect { WebsitePublisher::Netlify.new(env: ready_env.except("NETLIFY_SITE_NAME_PREFIX")) }.to raise_error(WebsitePublisher::NotConfigured)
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
    let(:sleeps) { [] }
    let(:now) { [ 0.0 ] }
    # Stands in for Timeout.timeout on the fake clock: a call that runs past
    # its budget ends exactly at the budget with Timeout::Error.
    let(:timer) do
      lambda do |seconds, &call|
        started = now[0]
        result = call.call
        if now[0] - started > seconds
          now[0] = started + seconds
          raise Timeout::Error
        end
        result
      end
    end
    let(:adapter) do
      described_class.new(env: ready_env, sleeper: ->(seconds) { sleeps << seconds; now[0] += seconds }, clock: -> { now[0] }, timer: timer)
    end
    let(:primary_host) { "harbor-tax.sites.sites-platform.example.test" }
    let(:files) { { "/index.html" => "<h1>Hi</h1>" } }
    let(:site_json) { { id: "site-1", name: "cp-harbor-tax", custom_domain: "harbor-tax.sites.sites-platform.example.test", domain_aliases: [] } }

    before do
      stub_request(:get, "#{api}/sites?filter=all&name=cp-harbor-tax").to_return(status: 200, body: [ site_json ].to_json)
    end

    it "sends the original binary bytes for a requested media digest" do
      bytes = "\xff\x00\x80".b
      path = "/assets/media/sample.webp"
      sha = Digest::SHA1.hexdigest(bytes)
      stub_request(:post, "#{api}/sites/site-1/deploys")
        .with(body: { files: { path => sha } }.to_json)
        .to_return(status: 200, body: { id: "dep-media", required: [ sha ] }.to_json)
      upload = stub_request(:put, "#{api}/deploys/dep-media/files#{path}")
        .with(body: bytes, headers: { "Content-Type" => "application/octet-stream" }).to_return(status: 200, body: "{}")
      stub_request(:get, "#{api}/deploys/dep-media").to_return(status: 200, body: { state: "ready" }.to_json)
      adapter.deploy(site_key: "harbor-tax", primary_host: primary_host, files: { path => bytes })
      expect(upload).to have_been_requested.once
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

    describe "a single deploy per publish (#1332)" do
      let!(:create) do
        stub_request(:post, "#{api}/sites/site-1/deploys").to_return(status: 200, body: { id: "dep-7", required: [] }.to_json)
      end

      it "hands back the deploy ID as soon as the host accepts it" do
        stub_request(:get, "#{api}/deploys/dep-7").to_return(status: 200, body: { state: "ready", ssl_url: "https://dep-7.example.test" }.to_json)
        polls = WebMock::RequestPattern.new(:get, "#{api}/deploys/dep-7")
        heard = []
        adapter.deploy(site_key: "harbor-tax", primary_host: primary_host, files: files,
          on_created: ->(id) { heard << [ id, WebMock::RequestRegistry.instance.times_executed(polls) ] })
        expect(heard).to eq([ [ "dep-7", 0 ] ])
      end

      it "polls only the same deploy when it's slow, backing off, and reports it unfinished at the deadline instead of creating another" do
        stub_request(:get, "#{api}/deploys/dep-7").to_return(status: 200, body: { state: "processing" }.to_json)

        expect { adapter.deploy(site_key: "harbor-tax", primary_host: primary_host, files: files) }
          .to raise_error(WebsitePublisher::DeployUnconfirmed) { |error|
            expect(error.deploy_id).to eq("dep-7")
            expect(error.message).to include("accepted deploy dep-7", "about 150 seconds", "last state: processing", "before publishing again")
            expect(error).not_to be_a(WebsitePublisher::Transient)
          }
        expect(create).to have_been_requested.once
        # Polls at 0, 2, 6, 12, 20, then every 10 seconds through 140; the budget ends at 150.
        expect(a_request(:get, "#{api}/deploys/dep-7")).to have_been_made.times(17)
        expect(sleeps.first(5)).to eq([ 2, 4, 6, 8, 10 ])
        expect(sleeps.max).to eq(described_class::DEPLOY_POLL_MAX_INTERVAL)
        expect(now[0]).to eq(described_class::DEPLOY_POLL_BUDGET)
      end

      it "stops at the deadline even when every status read stalls, shrinking the last read to fit" do
        polling = false
        read_timeouts = []
        allow(Net::HTTP).to receive(:start).and_wrap_original do |original, *args, **opts, &block|
          next original.call(*args, **opts, &block) unless polling

          read_timeouts << opts.fetch(:read_timeout)
          expect(opts.fetch(:open_timeout)).to be <= opts.fetch(:read_timeout)
          now[0] += opts.fetch(:read_timeout)
          raise Net::ReadTimeout
        end

        expect { adapter.deploy(site_key: "harbor-tax", primary_host: primary_host, files: files, on_created: ->(_) { polling = true }) }
          .to raise_error(WebsitePublisher::DeployUnconfirmed, /deploy dep-7 .*Net::ReadTimeout/)
        expect(read_timeouts).to eq([ 30, 30, 30, 30, 10 ])
        expect(now[0]).to be <= described_class::DEPLOY_POLL_BUDGET
        expect(create).to have_been_requested.once
      end

      it "bounds each whole status read (connect plus read) by the deadline, and never lets Net::HTTP retry a call" do
        polling = false
        starts = []
        allow(Net::HTTP).to receive(:start).and_wrap_original do |original, *args, **opts, &block|
          starts << opts
          next original.call(*args, **opts, &block) unless polling

          # A slow connect followed by a slow read: each within its own limit, together past the time left.
          now[0] += opts.fetch(:open_timeout) + opts.fetch(:read_timeout)
          Net::HTTPOK.new("1.1", "200", "OK").tap do |response|
            response.instance_variable_set(:@body, { state: "processing" }.to_json)
            response.instance_variable_set(:@read, true)
          end
        end

        expect { adapter.deploy(site_key: "harbor-tax", primary_host: primary_host, files: files, on_created: ->(_) { polling = true }) }
          .to raise_error(WebsitePublisher::DeployUnconfirmed, /deploy dep-7 .*Timeout::Error/)
        expect(now[0]).to eq(described_class::DEPLOY_POLL_BUDGET)
        expect(starts).to all(include(max_retries: 0))
        expect(starts.size).to be > 2
        expect(create).to have_been_requested.once
      end

      it "takes a ready answer that lands right at the deadline, and stops at once, without sleeping, on any other" do
        late_answer = lambda do |state|
          now[0] = 0.0
          stub_request(:get, "#{api}/deploys/dep-7").to_return(lambda { |_|
            now[0] = described_class::DEPLOY_POLL_BUDGET
            { status: 200, body: { state: state, ssl_url: "https://dep-7.example.test" }.to_json }
          })
        end

        late_answer.call("ready")
        expect(adapter.deploy(site_key: "harbor-tax", primary_host: primary_host, files: files).deploy_id).to eq("dep-7")

        late_answer.call("processing")
        expect { adapter.deploy(site_key: "harbor-tax", primary_host: primary_host, files: files) }
          .to raise_error(WebsitePublisher::DeployUnconfirmed, /last state: processing/)
        expect(sleeps).to be_empty
        expect(a_request(:get, "#{api}/deploys/dep-7")).to have_been_made.twice
        expect(create).to have_been_requested.twice
      end

      it "treats a deploy answer without a usable ID as an unclear answer" do
        [ "[]", "\"ok\"", { id: "   " }.to_json, { required: [] }.to_json ].each do |body|
          stub_request(:post, "#{api}/sites/site-1/deploys").to_return(status: 200, body: body)
          expect { adapter.deploy(site_key: "harbor-tax", primary_host: primary_host, files: files, on_created: ->(_) { raise "never" }) }
            .to raise_error(WebsitePublisher::DeployUnconfirmed, /no deploy ID.*may or may not have accepted it/) { |error| expect(error.deploy_id).to be_nil }
        end
        expect(a_request(:get, %r{/deploys/})).not_to have_been_made
      end

      it "reports an unclear answer to the deploy request as unconfirmed, and a rate limit as a plain refusal" do
        stub_request(:post, "#{api}/sites/site-1/deploys").to_timeout
        expect { adapter.deploy(site_key: "harbor-tax", primary_host: primary_host, files: files) }
          .to raise_error(WebsitePublisher::DeployUnconfirmed, /gave no clear answer .*may or may not have accepted it.*Check the site's deploys/) { |error|
            expect(error.deploy_id).to be_nil
          }

        stub_request(:post, "#{api}/sites/site-1/deploys").to_return(status: 502, body: "{}")
        expect { adapter.deploy(site_key: "harbor-tax", primary_host: primary_host, files: files) }
          .to raise_error(WebsitePublisher::DeployUnconfirmed, /HTTP 502/)

        stub_request(:post, "#{api}/sites/site-1/deploys").to_return(status: 429, body: "{}")
        expect { adapter.deploy(site_key: "harbor-tax", primary_host: primary_host, files: files) }
          .to raise_error(WebsitePublisher::RateLimited, /HTTP 429/)
        expect(a_request(:post, "#{api}/sites/site-1/deploys")).to have_been_made.times(3)
        expect(a_request(:get, %r{/deploys/})).not_to have_been_made
      end

      it "rides out a brief status-read hiccup on the same deploy" do
        stub_request(:get, "#{api}/deploys/dep-7")
          .to_return({ status: 503, body: "{}" }, { status: 429, body: "{}" }, { status: 200, body: { state: "ready", ssl_url: "https://dep-7.example.test" }.to_json })

        deploy = adapter.deploy(site_key: "harbor-tax", primary_host: primary_host, files: files)
        expect(deploy.deploy_id).to eq("dep-7")
        expect(create).to have_been_requested.once
      end

      it "names the deploy when an upload fails or the host rejects it, without another create" do
        stub_request(:post, "#{api}/sites/site-1/deploys")
          .to_return(status: 200, body: { id: "dep-7", required: [ Digest::SHA1.hexdigest(files["/index.html"]) ] }.to_json)
        stub_request(:put, "#{api}/deploys/dep-7/files/index.html").to_return(status: 502, body: "{}")
        expect { adapter.deploy(site_key: "harbor-tax", primary_host: primary_host, files: files) }
          .to raise_error(WebsitePublisher::DeployUnconfirmed, /deploy dep-7 .*HTTP 502/)

        stub_request(:put, "#{api}/deploys/dep-7/files/index.html").to_return(status: 200, body: "{}")
        stub_request(:get, "#{api}/deploys/dep-7").to_return(status: 200, body: { state: "error" }.to_json)
        expect { adapter.deploy(site_key: "harbor-tax", primary_host: primary_host, files: files) }
          .to raise_error(WebsitePublisher::DeployFailed, "The static host rejected the deploy (deploy dep-7)") { |error| expect(error.deploy_id).to eq("dep-7") }
        expect(create).to have_been_requested.twice
      end
    end

    it "fails clearly, before any deploy, when the host won't create a site because the name is taken" do
      stub_request(:get, "#{api}/sites?filter=all&name=cp-taken-label").to_return(status: 200, body: "[]")
      stub_request(:post, "#{api}/sites").with(body: { name: "cp-taken-label", custom_domain: primary_host }.to_json)
        .to_return(status: 422, body: { errors: { subdomain: [ "must be unique" ] } }.to_json)

      expect { adapter.deploy(site_key: "taken-label", primary_host: primary_host, files: files) }
        .to raise_error(WebsitePublisher::DeployFailed, /wouldn't create the site cp-taken-label; that name may already be taken .*HTTP 422/)
      expect(a_request(:post, %r{/deploys})).not_to have_been_made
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

    it "polls with the default Timeout.timeout timer without argument-arity errors" do
      default_timer_adapter = described_class.new(env: ready_env, sleeper: ->(_) { })
      stub_request(:post, "#{api}/sites/site-1/deploys")
        .to_return(status: 200, body: { id: "dep-default-timer", required: [] }.to_json)
      stub_request(:get, "#{api}/deploys/dep-default-timer")
        .to_return(status: 200, body: { id: "dep-default-timer", state: "ready", deploy_ssl_url: "https://dep-default-timer--cp-harbor-tax.netlify.app" }.to_json)

      result = default_timer_adapter.deploy(site_key: "harbor-tax", primary_host: primary_host, files: files)
      expect(result.deploy_id).to eq("dep-default-timer")
      expect(result.deploy_url).to eq("https://dep-default-timer--cp-harbor-tax.netlify.app")
    end
  end
end
