# frozen_string_literal: true

require "rails_helper"

RSpec.describe Rack::Attack do
  around do |example|
    previously_enabled = described_class.enabled
    described_class.enabled = true
    example.run
  ensure
    described_class.enabled = previously_enabled
  end

  it "dedicates a process-local store to rate limits by default" do
    expect(described_class.cache.store).to equal(RackAttackStore::MEMORY)
    expect(described_class.cache.store).not_to equal(RequestPathCache.store)
    expect(described_class.cache.store).to be_a(ActiveSupport::Cache::MemoryStore)
    expect(described_class.cache.store).not_to equal(Rails.cache)
  end

  it "allows API GET requests when the database-backed cache rejects writes" do
    failing_cache = double("read-only database cache")
    allow(failing_cache).to receive(:method_missing)
      .and_raise(PG::ReadOnlySqlTransaction, "cannot execute INSERT in a read-only transaction")
    allow(Rails).to receive(:cache).and_return(failing_cache)
    app = described_class.new(lambda { |_env| [ 200, { "Content-Type" => "text/plain" }, [ "ok" ] ] })

    response = Rack::MockRequest.new(app).get("/api/v1/auth/me", "REMOTE_ADDR" => "203.0.113.15")

    expect(response.status).to eq(200)
    expect(response.body).to eq("ok")
  end

  describe ".throttle_ip" do
    let(:request) do
      instance_double(
        ActionDispatch::Request,
        get_header: remote_addr,
        ip: forwarded_ip,
        post?: false
      )
    end
    let(:forwarded_ip) { "198.51.100.25" }

    before do
      allow(Rails.application.config.action_dispatch)
        .to receive(:trusted_proxies)
        .and_return([ IPAddr.new("10.0.0.0/8") ])
    end

    context "when the connection is direct" do
      let(:remote_addr) { "203.0.113.10" }

      it "ignores a spoofable forwarded address" do
        expect(described_class.throttle_ip(request)).to eq(remote_addr)
      end
    end

    context "when the connection comes from a trusted proxy" do
      let(:remote_addr) { "10.0.0.5" }

      it "uses the client address resolved by ActionDispatch::RemoteIp" do
        expect(described_class.throttle_ip(request)).to eq(forwarded_ip)
      end
    end
  end

  describe "the assisted W-4 throttle IP" do
    let(:edge_ip) { "203.0.113.10" }
    let(:client_ip) { "198.51.100.25" }
    let(:secret) { "synthetic assisted W-4 proxy key" }
    let(:claims) do
      {
        "iss" => "netlify", "exp" => 30.seconds.from_now.to_i, "ip" => client_ip,
        "deploy_context" => "production", "netlify_id" => "1b8a6258-1c42-4257-aed5-84616b44b504"
      }
    end

    before do
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("ASSISTED_W4_PROXY_SIGNING_SECRET").and_return(secret)
    end

    def throttle_ip(path, assertion:, method: "POST")
      request = Rack::Attack::Request.new(Rack::MockRequest.env_for(path, method: method,
        "REMOTE_ADDR" => edge_ip, "HTTP_X_ASSISTED_W4_PROXY_ASSERTION" => assertion,
        "HTTP_X_NF_CLIENT_CONNECTION_IP" => client_ip))
      described_class.throttle_ip(request)
    end

    it "uses the verified client IP only on the five proxied writes" do
      assertion = JWT.encode(claims, secret, "HS256")
      %w[
        /api/v1/admin/employees/42/w4_assisted_sessions
        /api/v1/client/employees/42/w4_assisted_sessions
        /api/v1/assisted_w4/sessions/redeem
        /api/v1/assisted_w4/sessions/abort
        /api/v1/assisted_w4/sessions/cancel
      ].each do |path|
        expect(throttle_ip(path, assertion: assertion)).to eq(client_ip)
      end
      expect(throttle_ip("/api/v1/assisted_w4/sessions/sign", assertion: assertion)).to eq(edge_ip)
      expect(throttle_ip("/api/v1/assisted_w4/sessions/redeem", assertion: assertion, method: "OPTIONS")).to eq(edge_ip)
    end

    it "preserves the IP key when a direct client sends an unverified assertion" do
      assertion = JWT.encode(claims, "synthetic wrong key", "HS256")
      expect(throttle_ip("/api/v1/assisted_w4/sessions/redeem", assertion: assertion)).to eq(edge_ip)
    end
  end

  describe "Digital W-9 rate limits" do
    include ActiveSupport::Testing::TimeHelpers

    let(:client) { Rack::MockRequest.new(described_class.new(->(_env) { [ 200, {}, [ "ok" ] ] })) }

    around do |example|
      freeze_time do
        described_class.cache.store.clear
        example.run
      ensure
        described_class.cache.store.clear
      end
    end

    def w9_post(action, ip:, link: "a" * 43, session: "b" * 43)
      client.post("/api/v1/public/w9_invites/#{action}", "REMOTE_ADDR" => ip,
        "HTTP_X_W9_LINK_SESSION" => link, "HTTP_X_W9_SESSION_TOKEN" => session)
    end

    %w[send_otp verify_otp].each do |action|
      it "limits #{action} by link session across networks and by IP across sessions" do
        session_limit = described_class.throttles.fetch("w9/#{action}_session").limit
        ip_limit = described_class.throttles.fetch("w9/#{action}_ip").limit
        session_limit.times do |i|
          expect(w9_post(action, ip: "203.0.113.#{i + 1}").status).to eq(200)
        end
        expect(w9_post(action, ip: "198.51.100.1").status).to eq(429)
        ip_limit.times do |i|
          link = Digest::SHA256.base64digest("fixture-#{i}").tr("+/", "-_").delete("=")
          expect(w9_post(action, ip: "192.0.2.12", link: link).status).to eq(200)
        end
        expect(w9_post(action, ip: "192.0.2.12", link: "c" * 43).status).to eq(429)
      end
    end

    %w[exchange not_meant_for_me].each do |action|
      it "limits #{action} by IP" do
        described_class.throttles.fetch("w9/#{action}_ip").limit.times do
          expect(w9_post(action, ip: "192.0.2.12").status).to eq(200)
        end
        expect(w9_post(action, ip: "192.0.2.12").status).to eq(429)
        expect(w9_post(action, ip: "192.0.2.13").status).to eq(200)
      end
    end

    it "shares a TIN preview and signing bucket for the same session across networks" do
      limit = described_class.throttles.fetch("w9/tin_session").limit
      limit.times { expect(w9_post("preview", ip: "198.51.100.1").status).to eq(200) }
      expect(w9_post("sign", ip: "192.0.2.12").status).to eq(429)
      expect(w9_post("sign", ip: "192.0.2.12", session: "d" * 43).status).to eq(200)
    end
  end

  describe "W-4 link rate limits" do
    include ActiveSupport::Testing::TimeHelpers

    let(:client) { Rack::MockRequest.new(described_class.new(->(_env) { [ 200, {}, [ "ok" ] ] })) }

    around do |example|
      freeze_time do
        described_class.cache.store.clear
        example.run
      ensure
        described_class.cache.store.clear
      end
    end

    def w4_post(action, ip:, link: "a" * 43, session: "b" * 43)
      client.post("/api/v1/public/w4_invites/#{action}", "REMOTE_ADDR" => ip,
        "HTTP_X_W4_LINK_SESSION" => link, "HTTP_X_W4_SESSION_TOKEN" => session)
    end

    %w[send_otp verify_otp].each do |action|
      it "limits #{action} by link session across networks and by IP across sessions" do
        session_limit = described_class.throttles.fetch("w4link/#{action}_session").limit
        ip_limit = described_class.throttles.fetch("w4link/#{action}_ip").limit
        session_limit.times { |i| expect(w4_post(action, ip: "203.0.113.#{i + 1}").status).to eq(200) }
        expect(w4_post(action, ip: "198.51.100.1").status).to eq(429)
        ip_limit.times do |i|
          link = Digest::SHA256.base64digest("fixture-#{i}").tr("+/", "-_").delete("=")
          expect(w4_post(action, ip: "192.0.2.12", link: link).status).to eq(200)
        end
        expect(w4_post(action, ip: "192.0.2.12", link: "c" * 43).status).to eq(429)
      end
    end

    %w[exchange not_meant_for_me].each do |action|
      it "limits #{action} by IP" do
        described_class.throttles.fetch("w4link/#{action}_ip").limit.times do
          expect(w4_post(action, ip: "192.0.2.12").status).to eq(200)
        end
        expect(w4_post(action, ip: "192.0.2.12").status).to eq(429)
        expect(w4_post(action, ip: "192.0.2.13").status).to eq(200)
      end
    end

    it "limits the form pages per signing session across networks, and per IP" do
      session_limit = described_class.throttles.fetch("w4link/form_session").limit
      session_limit.times { |i| expect(w4_post(%w[draft save_step confirm sign][i % 4], ip: "203.0.113.#{i + 1}").status).to eq(200) }
      expect(w4_post("sign", ip: "198.51.100.1").status).to eq(429)
      expect(w4_post("sign", ip: "198.51.100.1", session: "d" * 43).status).to eq(200)

      described_class.cache.store.clear
      ip_limit = described_class.throttles.fetch("w4link/form_ip").limit
      ip_limit.times { |i| expect(w4_post("save_step", ip: "192.0.2.40", session: Digest::SHA256.hexdigest(i.to_s)[0, 43]).status).to eq(200) }
      expect(w4_post("save_step", ip: "192.0.2.40", session: "e" * 43).status).to eq(429)
    end

    it "leaves the W-9 link's limits apart" do
      described_class.throttles.fetch("w4link/exchange_ip").limit.times { w4_post("exchange", ip: "192.0.2.12") }
      expect(client.post("/api/v1/public/w9_invites/exchange", "REMOTE_ADDR" => "192.0.2.12").status).to eq(200)
    end
  end

  describe "AIRE worker statement throttles" do
    let(:app) { described_class.new(lambda { |_env| [ 200, { "Content-Type" => "text/plain" }, [ "ok" ] ] }) }
    let(:worker) { "6f1c1d3e-9a4b-4c2d-8e7f-0a1b2c3d4e5f" }

    before { described_class.cache.store.clear }
    after { described_class.cache.store.clear }

    def fetch(path) = Rack::MockRequest.new(app).get(path, "REMOTE_ADDR" => "203.0.113.40")

    it "limits PDF reads per worker without blocking another worker or JSON reads" do
      pdf = "/api/v1/integrations/time_payroll/workers/#{worker}/statements/9/pdf"
      limit = described_class.throttles.fetch("worker_statements/pdf").limit

      statuses = Array.new(limit + 1) { fetch(pdf).status }
      expect(statuses.last).to eq(429)
      expect(statuses.first(limit)).to all(eq(200))
      expect(fetch("/api/v1/integrations/time_payroll/workers/#{worker}/statements/9").status).to eq(200)
      expect(fetch("/api/v1/integrations/time_payroll/workers/#{SecureRandom.uuid}/statements/9/pdf").status).to eq(200)
    end

    it "keys worker reads by worker and ignores other integration paths" do
      throttle = described_class.throttles.fetch("worker_statements/worker")
      request = ->(path) { Rack::Attack::Request.new(Rack::MockRequest.env_for(path, "REMOTE_ADDR" => "203.0.113.40")) }

      expect(throttle.block.call(request.call("/api/v1/integrations/time_payroll/workers/#{worker.upcase}/statements")))
        .to eq("203.0.113.40:#{worker}")
      expect(throttle.block.call(request.call("/api//v1/integrations/time_payroll/workers/#{worker}/%73tatements/9/pdf/")))
        .to eq("203.0.113.40:#{worker}")
      expect(throttle.block.call(request.call("/api/v1/integrations/time_payroll/events"))).to be_nil
    end
  end

  describe "employee and kiosk capacity limits" do
    include ActiveSupport::Testing::TimeHelpers

    let(:app) do
      attack = described_class.new(->(_env) { [ 200, { "content-type" => "text/plain" }, [ "ok" ] ] })
      PayrollTelemetry::Requests.new(attack)
    end
    let(:client) { Rack::MockRequest.new(app) }

    around do |example|
      freeze_time do
        described_class.cache.store.clear
        example.run
      ensure
        described_class.cache.store.clear
      end
    end

    [
      [ "employee/session", :get, "/api/v1/employee/context", 120, 60 ],
      [ "employee/activation_ip", :post, "/api/v1/employee/activate.json", 150, 900 ],
      [ "employee/activation_token", :post, "/api/v1/employee/invitations/activate", 5, 900 ],
      [ "employee/pdf", :get, "/api/v1/employee/pay_stubs/1/pdf", 15, 60 ],
      [ "employee/pdf", :get, "/api/v1/employee/statements/qb-1/pdf", 15, 60 ],
      [ "kiosk/ip", :post, "/api/v1/kiosk/punches", 60, 60 ]
    ].each do |throttle, method, path, limit, period|
      it "enforces #{throttle} and logs and counts each 429" do
        attempts = ->(i) {
          address = throttle == "employee/activation_token" ? "203.0.113.#{i + 1}" : "203.0.113.1"
          token = throttle == "employee/activation_ip" ? "token-#{i}" : "shared-token"
          client.public_send(method, path, "REMOTE_ADDR" => address, "CONTENT_TYPE" => "application/json",
            input: { token: token }.to_json)
        }
        limit.times { |i| expect(attempts.call(i).status).to eq(200) }

        allow(Rails.logger).to receive(:warn).and_call_original
        events = []
        capture = ->(*args) { events << args.last }
        ActiveSupport::Notifications.subscribed(capture, PayrollTelemetry::RATE_LIMIT_METRIC) do
          response = attempts.call(limit)
          expect(response.status).to eq(429)
          expect(response["Retry-After"]).to eq(period.to_s)
        end
        expect(events).to eq([ { throttle: throttle, count: 1 } ])
        expect(Rails.logger).to have_received(:warn).with(a_string_including(
          '"event":"http.rate_limited.payroll"', %("throttle":"#{throttle}"), '"status":429'
        )).once
        expect(client.get("/api/v1/admin/companies", "REMOTE_ADDR" => "203.0.113.1").status).to eq(200)
      end
    end

    describe "kiosk sign-in" do
      def sign_in(token:, address: "203.0.113.1", path: "/api/v1/kiosk/sessions")
        client.post(path, "REMOTE_ADDR" => address, "CONTENT_TYPE" => "application/json",
          "HTTP_X_KIOSK_DEVICE_TOKEN" => token, input: { worker_code: "1101", pin: "0000" }.to_json)
      end

      it "throttles the 13th sign-in in a minute from one device token, from any address" do
        12.times { |i| expect(sign_in(token: "kiosk_dev_one", address: "203.0.113.#{i + 1}").status).to eq(200) }
        response = sign_in(token: "kiosk_dev_one", address: "198.51.100.7", path: "/api//v1/kiosk/sessions/")
        expect(response.status).to eq(429)
        expect(response["Retry-After"]).to eq("60")
        expect(sign_in(token: "kiosk_dev_two").status).to eq(200)
        # Other kiosk paths keep only the shared kiosk/ip limit.
        expect(client.get("/api/v1/kiosk/status", "REMOTE_ADDR" => "203.0.113.1", "HTTP_X_KIOSK_DEVICE_TOKEN" => "kiosk_dev_one").status)
          .to eq(200)
      end

      it "throttles the 31st sign-in in a minute from one address across device tokens" do
        30.times { |i| expect(sign_in(token: "kiosk_dev_#{i}").status).to eq(200) }
        expect(sign_in(token: "kiosk_dev_extra").status).to eq(429)
        expect(sign_in(token: "kiosk_dev_extra", address: "203.0.113.99").status).to eq(200)
      end

      it "keys the device throttle on a digest, never the raw token" do
        request = Rack::Attack::Request.new(
          Rack::MockRequest.env_for("/api/v1/kiosk/sessions", method: :post, "HTTP_X_KIOSK_DEVICE_TOKEN" => " kiosk_dev_secret ")
        )
        key = described_class.kiosk_device_digest(request)
        expect(key).to eq("kiosk-device:#{Digest::SHA256.hexdigest('kiosk_dev_secret')}")
        expect(key).not_to include("kiosk_dev_secret")
        expect(described_class.kiosk_device_digest(Rack::Attack::Request.new(Rack::MockRequest.env_for("/api/v1/kiosk/sessions"))))
          .to be_nil
      end
    end

    it "counts encoded API prefixes against the existing API limit" do
      limit = described_class.throttles.fetch("api/ip").limit
      address = { "REMOTE_ADDR" => "203.0.113.1" }
      limit.times { expect(client.get("/api/v1/admin/companies", address).status).to eq(200) }

      response = client.get("/%61pi//v1/admin/companies/", address)
      expect(response.status).to eq(429)
      expect(response["Retry-After"]).to eq("60")
      expect(client.get("/%61pi", address).status).to eq(429)
      expect(client.get("/%61pis/v1/admin/companies", address).status).to eq(200)
    end

    it "counts encoded auth paths without matching lookalike namespaces" do
      limit = described_class.throttles.fetch("auth/ip").limit
      address = { "REMOTE_ADDR" => "203.0.113.1" }
      limit.times { expect(client.get("/api/v1/auth/me", address).status).to eq(200) }

      expect(client.get("/api//v1/%61uth/me/", address).status).to eq(429)
      expect(client.get("/api//v1/%61uthors", address).status).to eq(200)
    end

    [
      [ :get, "/api/v1/employee/context", "/%61pi//v1/%65mployee/context/", 120 ],
      [ :post, "/api/v1/employee/activate", "/api/v1/employee//%61ctivate/", 5 ],
      [ :get, "/api/v1/employee/pay_stubs/1/pdf", "/api//v1/employee/pay_stubs/1/%70df/", 15 ],
      [ :get, "/api/v1/employee/pay_stubs/1/download", "/api/v1/employee/pay_stubs/2/download", 15 ],
      [ :get, "/api/v1/employee/w2s/2025/download", "/api/v1/employee/w2s/2026/download.pdf", 15 ],
      [ :post, "/api/v1/kiosk/punches", "/api//v1/%6Biosk/punches/", 60 ]
    ].each do |method, canonical, equivalent, limit|
      it "shares the limit for #{canonical} with #{equivalent}" do
        options = { "REMOTE_ADDR" => "203.0.113.1", "CONTENT_TYPE" => "application/json", input: { token: "same-token" }.to_json }
        limit.times { expect(client.public_send(method, canonical, **options).status).to eq(200) }
        expect(client.public_send(method, equivalent, **options).status).to eq(429)
      end
    end

    [
      [ "application/x-www-form-urlencoded", "token=private-token", nil, 415 ],
      [ "application/json", { token: "private-token", padding: " " * 4096 }.to_json, nil, 413 ],
      [ "application/json", { token: "private-token", padding: " " * 4096 }.to_json, "1", 413 ],
      [ "application/json", { unrelated: "private-token" }.to_json, nil, 400 ]
    ].each do |content_type, payload, claimed_length, status|
      it "rejects invalid activation payloads before dispatch (#{status}, claimed length #{claimed_length.inspect})" do
        downstream = ->(_env) { raise "invalid activation reached the app" }
        env = Rack::MockRequest.env_for("/api//v1/employee/%61ctivate", method: :post, input: payload,
          "REMOTE_ADDR" => "203.0.113.1", "CONTENT_TYPE" => content_type)
        env["CONTENT_LENGTH"] = claimed_length
        actual, headers, body = described_class.new(downstream).call(env)
        expect(actual).to eq(status)
        expect(headers).to include("content-type" => "application/json", "cache-control" => "no-store")
        expect(JSON.parse(body.join)).to eq("error" => "Invalid activation request")
      end
    end

    it "leaves payroll, AIRE events, and lookalike paths outside the new limits" do
      paths = %w[
        /api/v1/admin/employees/1/pay_stubs/2/pdf /api/v1/client/pay_stubs/2/download
        /api/v1/integrations/aire/events /api//v1/%65mployee_directory /api/v1/%6Biosk_status
        /api/v1/form_500s/download /api/v1/finance/context
      ]
      paths.each_with_index do |path, i|
        121.times { expect(client.get(path, "REMOTE_ADDR" => "203.0.113.#{i + 1}").status).to eq(200) }
      end
    end

    it "accepts a printed code in place of a token and limits each code across addresses" do
      post = ->(path, body, i) {
        client.post(path, "REMOTE_ADDR" => "203.0.113.#{i + 1}", "CONTENT_TYPE" => "application/json", input: body.to_json)
      }
      5.times { |i| expect(post.call("/api/v1/employee/activation", { code: "ACDEF-GHJKM" }, i).status).to eq(200) }
      # The same code, typed differently, on the claim route shares the limit.
      expect(post.call("/api/v1/employee/links/claim", { code: "acdefghjkm" }, 9).status).to eq(429)
      # A token with the same text is a different secret.
      expect(post.call("/api/v1/employee/activation", { token: "ACDEFGHJKM" }, 10).status).to eq(200)
      expect(post.call("/api/v1/employee/links/claim", { code: "", token: "" }, 11).status).to eq(400)
    end

    it "keys the limit on the credential the check verifies: an overlong or blank token falls back to the code" do
      post = ->(body, i) {
        client.post("/api/v1/employee/activation", "REMOTE_ADDR" => "203.0.113.#{i + 1}",
          "CONTENT_TYPE" => "application/json", input: body.to_json)
      }
      key = ->(body) {
        env = Rack::MockRequest.env_for("/api/v1/employee/activation", method: :post, input: body.to_json,
          "CONTENT_TYPE" => "application/json")
        request = Rack::Attack::Request.new(env)
        described_class.activation_payload_status(request)
        request.env["payroll.activation_token_digest"]
      }
      code_only = key.call(code: "ACDEFGHJKM")
      expect(key.call(code: "ACDEFGHJKM", token: "t" * 257)).to eq(code_only)
      expect(key.call(code: "ACDEFGHJKM", token: "   ")).to eq(code_only)
      expect(code_only).to eq(EmployeeLinks::Credentials.select(token: nil, code: "acdef-ghjkm").throttle_key)

      5.times { |i| expect(post.call({ code: "ACDEFGHJKM", token: "x#{i}" * 200 }, i).status).to eq(200) }
      expect(post.call({ code: "ACDEFGHJKM" }, 9).status).to eq(429)
      # An overlong token with no usable code names no credential at all.
      expect(post.call({ token: "t" * 257 }, 10).status).to eq(400)
      expect(post.call({ code: "TOO-SHORT" }, 11).status).to eq(400)
    end

    it "refuses a check field in the query string so no layer reads a different credential" do
      downstream = ->(_env) { raise "a conflicting credential reached the app" }
      %w[token=other code=ACDEFGHJKM date_of_birth=1990-01-01 ssn_last4=1234].each do |query|
        env = Rack::MockRequest.env_for("/api/v1/employee/activation?#{query}", method: :post,
          input: { token: "body-token" }.to_json, "REMOTE_ADDR" => "203.0.113.1", "CONTENT_TYPE" => "application/json")
        status, _headers, body = described_class.new(downstream).call(env)
        expect([ status, JSON.parse(body.join) ]).to eq([ 400, { "error" => "Invalid activation request" } ])
      end
    end

    it "leaves the activation body intact for downstream handlers" do
      downstream = ->(env) { [ 200, { "content-type" => "application/json" }, [ env["rack.input"].read ] ] }
      payload = { token: "secret-activation-token" }.to_json
      response = Rack::MockRequest.new(described_class.new(downstream)).post("/api/v1/employee/activate",
        "REMOTE_ADDR" => "203.0.113.1", "CONTENT_TYPE" => "application/json", input: payload)
      expect(response.body).to eq(payload)
    end
  end

  describe "one restaurant's shared Wi-Fi" do
    include ActiveSupport::Testing::TimeHelpers

    let(:app) do
      PayrollTelemetry::Requests.new(described_class.new(->(_env) { [ 200, { "content-type" => "application/json" }, [ "{}" ] ] }))
    end
    let(:client) { Rack::MockRequest.new(app) }
    let(:wifi) { "203.0.113.77" }
    let(:origin) { "https://wifidiner.shimizu-technology.com" }
    let!(:company) do
      create(:company, subdomain_slug: "wifidiner").tap do |company|
        company.client_operating_profiles.create!(effective_on: PayrollBusinessClock.today, version: 1,
          offering: "payroll_service", hours_source: "manual", options: { subdomain_enabled: true })
        TenantSubdomainRegistry.invalidate!
      end
    end

    around do |example|
      freeze_time do
        described_class.cache.store.clear
        example.run
      ensure
        described_class.cache.store.clear
      end
    end

    let(:issuer) { "https://clerk.wifi.example.test" }
    let(:signing_key) { OpenSSL::PKey::RSA.generate(2048) }
    let(:jwk) { JWT::JWK.new(signing_key) }

    # Session limits key only on tokens that verify; this verifier trusts a
    # local key, as ClerkTokenVerifier does Clerk's JWKS.
    before do
      verifier = ClerkTokenVerifier.new(
        env: { "CLERK_ISSUER" => issuer, "CLERK_AUTHORIZED_PARTIES" => "https://payroll.example.test" },
        cache: ActiveSupport::Cache::MemoryStore.new,
        http_get: ->(_uri) { [ 200, { "keys" => [ jwk.export.deep_stringify_keys ] } ] }
      )
      allow(ClerkTokenVerifier).to receive(:new).and_return(verifier)
    end

    def bearer(session, azp: origin, key: signing_key)
      claims = { sid: session, sub: "user_x", iss: issuer, azp: azp, iat: Time.current.to_i, exp: 5.minutes.from_now.to_i }
      "Bearer #{JWT.encode(claims, key, 'RS256', kid: jwk.kid)}"
    end

    # Same shape and kid, but signed with another key.
    def forged_bearer(session)
      bearer(session, key: OpenSSL::PKey::RSA.generate(2048))
    end

    # The tenant site preflights every call (max_age 0), without a session.
    def phone(method, path, session: nil, body: nil, authorization: nil, from: origin)
      preflight = client.options(path, "REMOTE_ADDR" => wifi, "HTTP_ORIGIN" => from,
        "HTTP_ACCESS_CONTROL_REQUEST_METHOD" => method.to_s.upcase)
      return preflight if preflight.status == 429

      headers = { "REMOTE_ADDR" => wifi, "HTTP_ORIGIN" => from }
      headers["HTTP_AUTHORIZATION"] = authorization || bearer(session) if authorization || session
      if body
        headers["CONTENT_TYPE"] = "application/json"
        headers[:input] = body.to_json
      end
      client.public_send(method, path, headers)
    end

    it "lets 30 phones sign up, load /auth/me, browse and download stubs together" do
      statuses = Array.new(30) do |i|
        session = "sess_phone#{i}"
        [
          *Array.new(2) { phone(:post, "/api/v1/employee/activation", body: { token: "invite-#{i}" }) },
          *Array.new(3) { phone(:get, "/api/v1/auth/me", session: session) },
          *Array.new(15) { phone(:get, "/api/v1/employee/context", session: session) },
          *Array.new(5) { phone(:get, "/api/v1/employee/pay_stubs/#{i}/pdf", session: session) }
        ].map(&:status)
      end

      expect(statuses.flatten.tally).to eq(200 => 30 * 25)
    end

    it "still limits each phone on its own, with a readable CORS answer for the tenant site" do
      20.times { expect(phone(:get, "/api/v1/auth/me", session: "sess_busy").status).to eq(200) }

      throttled = phone(:get, "/api/v1/auth/me", session: "sess_busy")
      expect(throttled.status).to eq(429)
      expect(throttled.headers).to include("access-control-allow-origin" => origin, "access-control-allow-credentials" => "true")
      expect(phone(:get, "/api/v1/auth/me", session: "sess_other").status).to eq(200)

      15.times { phone(:get, "/api/v1/employee/pay_stubs/1/pdf", session: "sess_busy") }
      expect(phone(:get, "/api/v1/employee/pay_stubs/1/pdf", session: "sess_busy").status).to eq(429)
    end

    describe "the W-9 number check" do
      let(:check_path) { "/api/v1/employee/w9/check_tin" }
      let(:body) { { w9: { tin_type: "ssn", tin: "899-43-1010" } } }

      it "lets a person fix plenty of typos, then limits that session on its own" do
        limit = described_class.throttles.fetch("w9/check_tin_session").limit
        expect(limit).to be >= 20
        expect(described_class.throttles.fetch("w9/check_tin_session").period).to eq(15.minutes)
        limit.times { expect(phone(:post, check_path, session: "sess_typos", body: body).status).to eq(200) }
        expect(phone(:post, check_path, session: "sess_typos", body: body).status).to eq(429)
        expect(phone(:post, check_path, session: "sess_neighbour", body: body).status).to eq(200)
        # Preview and sign keep their own bucket.
        expect(phone(:post, "/api/v1/employee/w9/preview", session: "sess_typos", body: body).status).to eq(200)
      end

      it "keeps a per-IP limit when every check is a new session" do
        limit = described_class.throttles.fetch("w9/check_tin_ip").limit
        expect(limit).to be > described_class.throttles.fetch("w9/check_tin_session").limit * 3
        statuses = Array.new(limit + 1) { |i| phone(:post, check_path, session: "sess_wifi#{i}", body: body).status }
        expect(statuses.first(limit).uniq).to eq([ 200 ])
        expect(statuses.last).to eq(429)
      end
    end

    it "keeps a per-IP backstop when every request is a new session" do
      1500.times { |i| phone(:get, "/api/v1/employee/context", session: "sess_many#{i}") }
      expect(phone(:get, "/api/v1/employee/context", session: "sess_fresh").status).to eq(429)
    end

    it "keys nothing on an unverified session: forged tokens share the per-IP limits and can't drain a real session" do
      20.times { |i| phone(:get, "/api/v1/auth/me", authorization: forged_bearer("sess_forged#{i}")) }
      expect(phone(:get, "/api/v1/auth/me", authorization: forged_bearer("sess_one_more")).status).to eq(429)

      # Forging the victim's sid doesn't spend the victim's bucket.
      described_class.cache.store.clear
      19.times { phone(:get, "/api/v1/auth/me", authorization: forged_bearer("sess_victim")) }
      expect(phone(:get, "/api/v1/auth/me", session: "sess_victim").status).to eq(200)

      described_class.cache.store.clear
      120.times { |i| phone(:get, "/api/v1/employee/context", authorization: forged_bearer("sess_forged#{i}")) }
      expect(phone(:get, "/api/v1/employee/context", authorization: forged_bearer("sess_next")).status).to eq(429)
      expect(phone(:get, "/api/v1/employee/context", session: "sess_real").status).to eq(200)
    end

    it "gives the tenant exemption only to a registered client origin on /auth/me" do
      unregistered = "https://unknown.shimizu-technology.com"
      20.times { |i| phone(:get, "/api/v1/auth/me", session: "sess_u#{i}", from: unregistered) }
      expect(phone(:get, "/api/v1/auth/me", session: "sess_u_next", from: unregistered).status).to eq(429)

      described_class.cache.store.clear
      20.times { |i| client.post("/api/v1/invitations/accept", "REMOTE_ADDR" => wifi, "HTTP_ORIGIN" => origin,
        "HTTP_AUTHORIZATION" => bearer("sess_inv#{i}")) }
      expect(client.post("/api/v1/invitations/accept", "REMOTE_ADDR" => wifi, "HTTP_ORIGIN" => origin,
        "HTTP_AUTHORIZATION" => bearer("sess_inv_next")).status).to eq(429)
    end

    it "keeps strict per-invite limits and adds tenant CORS to a rejected sign-up body" do
      5.times { phone(:post, "/api/v1/employee/activation", body: { code: "ACDEF-GHJKM" }) }
      expect(phone(:post, "/api/v1/employee/activation", body: { code: "ACDEFGHJKM" }).status).to eq(429)

      rejected = phone(:post, "/api/v1/employee/activation", body: { email: "someone@example.net" })
      expect(rejected.status).to eq(400)
      expect(rejected.headers["access-control-allow-origin"]).to eq(origin)

      unknown = client.post("/api/v1/employee/activation", "REMOTE_ADDR" => wifi, "CONTENT_TYPE" => "application/json",
        "HTTP_ORIGIN" => "https://unknown.shimizu-technology.com", input: "{}")
      expect(unknown.headers).not_to include("access-control-allow-origin")
    end

    it "leaves staff on the main origin with the per-IP auth limit" do
      20.times { |i| client.get("/api/v1/auth/me", "REMOTE_ADDR" => wifi, "HTTP_AUTHORIZATION" => bearer("sess_staff#{i}")) }
      expect(client.get("/api/v1/auth/me", "REMOTE_ADDR" => wifi, "HTTP_AUTHORIZATION" => bearer("sess_new")).status).to eq(429)
    end

    it "lets 60 phones on one Wi-Fi install the branded employee app at once while still bounding manifest and icon reads" do
      manifest_path = "/api/v1/public/tenant_branding/manifest/wifidiner.webmanifest"
      icon_paths = %w[
        /api/v1/public/tenant_branding/icons/wifidiner/v1-0123456789abcdef-favicon-32.png
        /api/v1/public/tenant_branding/icons/wifidiner/v1-0123456789abcdef-apple-touch-180.png
        /api/v1/public/tenant_branding/icons/wifidiner/v1-0123456789abcdef-icon-192.png
        /api/v1/public/tenant_branding/icons/wifidiner/v1-0123456789abcdef-1898cf-maskable-512.png
      ]
      statuses = Array.new(60) do
        [
          client.get("/api/v1/public/tenant_branding?slug=wifidiner", "REMOTE_ADDR" => wifi, "HTTP_ORIGIN" => origin),
          client.get("/api/v1/public/tenant_branding/logo/wifidiner/0123456789abcdef.png", "REMOTE_ADDR" => wifi),
          client.get(manifest_path, "REMOTE_ADDR" => wifi),
          *icon_paths.map { |icon_path| client.get(icon_path, "REMOTE_ADDR" => wifi) }
        ].map(&:status)
      end

      expect(statuses.flatten.tally).to eq(200 => 60 * 7)

      # Manifest and icons remain bounded by their own dedicated buckets.
      described_class.cache.store.clear
      manifest_limit = described_class.throttles.fetch("tenant_manifest/ip").limit
      manifest_limit.times { expect(client.get(manifest_path, "REMOTE_ADDR" => wifi).status).to eq(200) }
      throttled_manifest = client.get(manifest_path, "REMOTE_ADDR" => wifi, "HTTP_ORIGIN" => origin)
      expect(throttled_manifest.status).to eq(429)
      expect(throttled_manifest["Retry-After"]).to eq("60")
      expect(throttled_manifest.headers["access-control-allow-origin"]).to eq(origin)

      described_class.cache.store.clear
      icons_limit = described_class.throttles.fetch("tenant_icons/ip").limit
      icons_limit.times { expect(client.get(icon_paths.first, "REMOTE_ADDR" => wifi).status).to eq(200) }
      throttled_icon = client.get(icon_paths.first, "REMOTE_ADDR" => wifi)
      expect(throttled_icon.status).to eq(429)
      expect(throttled_icon["Retry-After"]).to eq("60")
    end
  end

  describe "Tax staff internal verify rate limits" do
    include ActiveSupport::Testing::TimeHelpers

    let(:client) { Rack::MockRequest.new(described_class.new(->(_env) { [ 200, {}, [ "ok" ] ] })) }
    let(:tax_server_ip) { "198.51.100.77" }
    let(:verify_path) { "/api/v1/internal/tax_staff_access/verify" }

    around do |example|
      freeze_time do
        described_class.cache.store.clear
        example.run
      ensure
        described_class.cache.store.clear
      end
    end

    it "excludes /api/v1/internal/ from api/ip and applies the dedicated internal_tax_staff_verify/ip cap" do
      verify_request = Rack::Attack::Request.new(
        Rack::MockRequest.env_for(verify_path, method: "POST", "REMOTE_ADDR" => tax_server_ip)
      )
      expect(described_class.throttles.fetch("api/ip").block.call(verify_request)).to be_nil
      expect(described_class.throttles.fetch("internal_tax_staff_verify/ip").block.call(verify_request)).to eq(tax_server_ip)

      api_limit = described_class.throttles.fetch("api/ip").limit
      internal_limit = described_class.throttles.fetch("internal_tax_staff_verify/ip").limit
      expect(internal_limit).to be > api_limit

      # Exceeding api/ip from a single outbound Tax server IP does not throttle internal verify.
      (api_limit + 5).times do
        expect(client.post(verify_path, "REMOTE_ADDR" => tax_server_ip).status).to eq(200)
      end

      # Reaching internal_tax_staff_verify/ip still bounds abuse with 429.
      described_class.cache.store.clear
      internal_limit.times do
        expect(client.post(verify_path, "REMOTE_ADDR" => tax_server_ip).status).to eq(200)
      end
      throttled = client.post(verify_path, "REMOTE_ADDR" => tax_server_ip)
      expect(throttled.status).to eq(429)
      expect(throttled["Retry-After"]).to eq("60")
    end
  end

  describe "Tax intake front-desk tablet allowance" do
    include ActiveSupport::Testing::TimeHelpers

    let(:client) { Rack::MockRequest.new(described_class.new(->(_env) { [ 200, {}, [ "ok" ] ] })) }
    let(:intake_path) { "/api/v1/public/tax_intake/submissions" }
    let(:office_code) { TaxIntakeOfficeToken.issue(organization_id: 41).first }
    # Every hosted request resolves to the same Cloudflare hop, so the
    # tablet and anonymous visitors share an address here on purpose.
    let(:shared_hop) { "203.0.113.10" }

    around do |example|
      # The start of an hour, so a minute's travel never crosses into the next hourly bucket.
      travel_to(Time.utc(2027, 2, 8, 9, 0, 0)) do
        described_class.cache.store.clear
        example.run
      ensure
        described_class.cache.store.clear
      end
    end

    def submit(code: nil, address: shared_hop)
      headers = { "REMOTE_ADDR" => address, "CONTENT_TYPE" => "application/json", input: "{}" }
      headers[TaxIntakeOfficeToken::RACK_HEADER] = code if code
      client.post(intake_path, headers)
    end

    def discriminators(code: nil, path: intake_path)
      env = Rack::MockRequest.env_for(path, method: "POST", "REMOTE_ADDR" => shared_hop)
      env[TaxIntakeOfficeToken::RACK_HEADER] = code if code
      request = Rack::Attack::Request.new(env)
      %w[tax_intake/submissions_ip tax_intake/submissions_office].index_with do |name|
        described_class.throttles.fetch(name).block.call(request)
      end
    end

    it "moves a valid tablet code to the organization's 300 per hour bucket and keeps 30 per hour per IP for everyone else" do
      expect(described_class.throttles.fetch("tax_intake/submissions_ip").limit).to eq(30)
      expect(described_class.throttles.fetch("tax_intake/submissions_office").limit).to eq(300)
      expect(described_class.throttles.fetch("tax_intake/submissions_office").period).to eq(1.hour)

      expect(discriminators(code: office_code)).to eq("tax_intake/submissions_ip" => nil, "tax_intake/submissions_office" => "tax-intake-office:41")
      expect(discriminators).to eq("tax_intake/submissions_ip" => shared_hop, "tax_intake/submissions_office" => nil)

      30.times { expect(submit.status).to eq(200) }
      response = submit
      expect(response.status).to eq(429)
      expect(response["Retry-After"]).to eq("3600")
      # The anonymous bucket is full, but the tablet on the same address isn't in it.
      60.times { expect(submit(code: office_code).status).to eq(200) }
    end

    it "throttles the organization's tablets after 300 submissions in an hour, across codes" do
      second_code = TaxIntakeOfficeToken.issue(organization_id: 41).first
      300.times do |i|
        travel 1.minute if i == 200
        expect(submit(code: i.even? ? office_code : second_code).status).to eq(200)
      end
      response = submit(code: office_code)
      expect(response.status).to eq(429)
      expect(response["Retry-After"]).to eq("3600")
      expect(submit(code: TaxIntakeOfficeToken.issue(organization_id: 42).first).status).to eq(200)
    end

    it "keeps the per-IP limit for a tampered, expired or withdrawn code, and leaves uploads alone" do
      expect(discriminators(code: "#{office_code}x")).to include("tax_intake/submissions_ip" => shared_hop, "tax_intake/submissions_office" => nil)
      expired = TaxIntakeOfficeToken.issue(organization_id: 41, now: 2.years.ago).first
      expect(discriminators(code: expired)).to include("tax_intake/submissions_ip" => shared_hop)

      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with(TaxIntakeOfficeToken::GENERATION_ENV).and_return("2")
      expect(discriminators(code: office_code)).to include("tax_intake/submissions_ip" => shared_hop)

      upload_path = "#{intake_path}/#{SecureRandom.uuid}/documents"
      expect(discriminators(code: office_code, path: upload_path)).to eq("tax_intake/submissions_ip" => nil, "tax_intake/submissions_office" => nil)
    end

    it "applies the per-IP limit when checking the code fails" do
      allow(TaxIntakeOfficeToken).to receive(:verify).and_raise(StandardError, "verifier failed")

      expect(discriminators(code: office_code)).to eq("tax_intake/submissions_ip" => shared_hop, "tax_intake/submissions_office" => nil)
      30.times { expect(submit(code: office_code).status).to eq(200) }
      expect(submit(code: office_code).status).to eq(429)
    end
  end
end
