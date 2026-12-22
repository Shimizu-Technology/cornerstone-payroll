# frozen_string_literal: true

require "rails_helper"

RSpec.describe CanonicalProxyHeaders do
  let(:seen) { {} }
  let(:app) { described_class.new(->(env) { seen.replace(env); [ 200, {}, [ "ok" ] ] }) }
  let(:render_proxy) { "10.209.25.240" }
  let(:edge) { "172.70.1.2" }
  let(:client) { "198.51.100.25" }

  def call(xff:, cf: nil, remote: render_proxy, **extra)
    env = Rack::MockRequest.env_for("/api/v1/auth/me", "REMOTE_ADDR" => remote)
    env["HTTP_X_FORWARDED_FOR"] = xff if xff
    env["HTTP_CF_CONNECTING_IP"] = cf if cf
    extra.each { |name, value| env[name.to_s] = value }
    app.call(env)
    seen
  end

  def resolved(**options)
    ActionDispatch::Request.new(call(**options)).remote_ip
  end

  describe "the Render + Cloudflare shape" do
    it "uses the address Cloudflare appended and keeps the original chain" do
      env = call(xff: "#{client}, #{edge}", cf: client)

      expect(env["HTTP_X_FORWARDED_FOR"]).to eq(client)
      expect(env[described_class::ORIGINAL_FORWARDED_FOR]).to eq("#{client}, #{edge}")
      expect(ActionDispatch::Request.new(env).remote_ip).to eq(client)
      expect(Rack::Request.new(env).ip).to eq(client)
    end

    it "ignores entries the client put before the Cloudflare hop" do
      expect(resolved(xff: "203.0.113.9, 172.70.9.9, #{client}, #{edge}", cf: client)).to eq(client)
    end

    it "skips private hops Render adds after the edge" do
      expect(resolved(xff: "#{client}, #{edge}, 10.1.2.3", cf: client)).to eq(client)
    end

    it "handles an IPv6 client, written either way" do
      expect(resolved(xff: "2001:db8::25, #{edge}", cf: "2001:DB8:0:0::25")).to eq("2001:db8::25")
    end

    it "handles an IPv6 Cloudflare edge" do
      expect(resolved(xff: "#{client}, 2606:4700::6810:1", cf: client)).to eq(client)
    end

    it "unmaps an IPv4-mapped client" do
      expect(resolved(xff: "::ffff:#{client}, #{edge}", cf: client)).to eq(client)
    end

    it "accepts a client that is itself a Cloudflare address, such as a Worker" do
      worker = "2a06:98c0:3600::103"
      expect(resolved(xff: "203.0.113.9, #{worker}, #{edge}", cf: worker)).to eq(worker)
    end

    it "still resolves the client behind an overlong client-supplied prefix" do
      prefix = ([ "203.0.113.9" ] * 500).join(", ")
      env = call(xff: "#{prefix}, #{client}, #{edge}", cf: client)

      expect(env["HTTP_X_FORWARDED_FOR"]).to eq(client)
    end

    it "cannot be opted out of with a run of empty entries" do
      expect(resolved(xff: "#{',' * 19}#{client}, #{edge}", cf: client)).to eq(client)
      expect(resolved(xff: "#{',' * 5000} #{client}, #{edge}, 10.1.2.3", cf: client)).to eq(client)
    end

    it "keeps today's chain when Render adds more private hops than it ever has" do
      xff = "#{client}, #{edge}, 10.1.2.3, 10.1.2.4, 10.1.2.5, 10.1.2.6"

      expect(call(xff: xff, cf: client)["HTTP_X_FORWARDED_FOR"]).to eq(xff)
    end

    it "still strips Forwarded and Client-Ip" do
      env = call(xff: "#{client}, #{edge}", cf: client, "HTTP_FORWARDED" => "for=203.0.113.9", "HTTP_CLIENT_IP" => "203.0.113.9")

      expect(env).not_to have_key("HTTP_FORWARDED")
      expect(env).not_to have_key("HTTP_CLIENT_IP")
    end
  end

  describe "spoof attempts and unknown shapes keep today's chain" do
    {
      "a direct connection with Cloudflare-looking headers" =>
        { remote: "203.0.113.10", xff: "198.51.100.25, 172.70.1.2", cf: "198.51.100.25" },
      "a forged X-Forwarded-For when the last hop is not Cloudflare" =>
        { xff: "203.0.113.9, 198.51.100.25" },
      "a forged CF-Connecting-IP when the last hop is not Cloudflare" =>
        { xff: "198.51.100.25", cf: "203.0.113.9" },
      "a forged True-Client-IP when the last hop is not Cloudflare" =>
        { xff: "198.51.100.25", "HTTP_TRUE_CLIENT_IP" => "203.0.113.9" },
      "CF-Connecting-IP that disagrees with the Cloudflare-appended entry" =>
        { xff: "198.51.100.25, 172.70.1.2", cf: "203.0.113.9" },
      "a Cloudflare hop without CF-Connecting-IP" =>
        { xff: "198.51.100.25, 172.70.1.2" },
      "True-Client-IP alone behind Cloudflare" =>
        { xff: "198.51.100.25, 172.70.1.2", "HTTP_TRUE_CLIENT_IP" => "203.0.113.9" },
      "a private address left of the Cloudflare hop" =>
        { xff: "203.0.113.9, 10.0.0.9, 172.70.1.2", cf: "10.0.0.9" },
      "only a Cloudflare hop" =>
        { xff: "172.70.1.2", cf: "203.0.113.9" },
      "a CIDR instead of an address" =>
        { xff: "198.51.100.0/24, 172.70.1.2", cf: "198.51.100.0/24" },
      "an address with a port" =>
        { xff: "198.51.100.25:443, 172.70.1.2", cf: "198.51.100.25:443" }
    }.each do |label, options|
      it "for #{label}" do
        env = call(**options)

        expect(env["HTTP_X_FORWARDED_FOR"]).to eq(options[:xff])
        expect(env).not_to have_key(described_class::ORIGINAL_FORWARDED_FOR)
      end
    end

    it "never lets the client's own header pick the address Rails resolves" do
      expect(resolved(xff: "203.0.113.9, 198.51.100.25", cf: "203.0.113.9", "HTTP_TRUE_CLIENT_IP" => "203.0.113.9"))
        .to eq("198.51.100.25")
      expect(resolved(xff: "198.51.100.25, #{edge}", cf: "203.0.113.9")).to eq(edge)
    end

    it "leaves requests without X-Forwarded-For alone" do
      expect(call(xff: nil, cf: client)).not_to have_key("HTTP_X_FORWARDED_FOR")
    end
  end

  describe "fallback warnings" do
    let(:logger) { instance_double(Logger, warn: nil) }

    before { allow(Rails).to receive(:logger).and_return(logger) }

    it "warns once per reason, naming only the reason" do
      2.times { call(xff: "#{client}, #{edge}") }
      2.times { call(xff: "#{client}, #{edge}", cf: "203.0.113.9") }

      expect(logger).to have_received(:warn).twice
      expect(logger).to have_received(:warn).with(/\(cf_connecting_ip_missing\)\z/).once
      expect(logger).to have_received(:warn).with(/\(cf_connecting_ip_mismatch\)\z/).once
      expect(logger).not_to have_received(:warn).with(/\d+\.\d+\.\d+\.\d+|[0-9a-f]*:[0-9a-f]*:/i)
    end

    it "does not warn when the request never came through Cloudflare" do
      call(xff: "203.0.113.9, #{client}", cf: "203.0.113.9")

      expect(logger).not_to have_received(:warn)
    end
  end

  describe CloudflareIpRanges do
    it "recognises published edges and nothing else" do
      expect(described_class.include?(IPAddr.new("172.70.1.2"))).to be(true)
      expect(described_class.include?(IPAddr.new("2606:4700::1"))).to be(true)
      expect(described_class.include?(IPAddr.new("198.51.100.25"))).to be(false)
      expect(described_class.include?(IPAddr.new("10.0.0.1"))).to be(false)
      expect(described_class.include?(nil)).to be(false)
    end

    it "flags the list once it has not been reviewed for six months" do
      expect(described_class.stale?(described_class::REVIEWED_ON + 180)).to be(false)
      expect(described_class.stale?(described_class::REVIEWED_ON + 181)).to be(true)
    end
  end
end
