# frozen_string_literal: true

require "rails_helper"
require "openssl"

# ops/local-prod's Clerk stub mode signs its own session tokens
# (stub_session.py). ClerkTokenVerifier, the one place every session token is
# checked (staff, client, employee, Tax portal, Tax staff, rate limiting,
# readiness), accepts them only with DEPLOYMENT_ENV=local and
# LOCAL_CLERK_MODE=stub, and accepts nothing else then (M1.3).
RSpec.describe ClerkTokenVerifier, "stub session token containment" do
  let(:key) { OpenSSL::PKey::RSA.generate(2048) }
  let(:stub_kid) { "stub-0123456789abcdef" }
  let(:staff_origin) { "https://payroll.cornerstone.localhost:8443" }
  let(:stub_base) { "https://clerk-stub.cornerstone.localhost:8443" }
  let(:jwks) { [ JWT::JWK.new(key, kid: stub_kid).export.merge(alg: "RS256", use: "sig").transform_keys(&:to_s) ] }
  let(:fetched) { [] }
  let(:http_get) { ->(uri) { fetched << uri.to_s; [ 200, { "keys" => jwks } ] } }
  let(:stub_env) do
    { "DEPLOYMENT_ENV" => "local", "LOCAL_CLERK_MODE" => "stub", "CLERK_ISSUER" => LocalDeployment::STUB_CLERK_ISSUER,
      "CLERK_API_BASE" => stub_base, "CLERK_AUTHORIZED_PARTIES" => staff_origin, "TENANT_ROOT_DOMAIN" => "cornerstone.localhost",
      "LOCAL_HTTPS_PORT" => "8443" }
  end

  def stub_token(kid: stub_kid, iss: LocalDeployment::STUB_CLERK_ISSUER, signer: key)
    now = Time.now.to_i
    JWT.encode({ "iss" => iss, "sub" => "user_stub0001", "azp" => staff_origin, "sid" => "sess_stub1", "iat" => now, "nbf" => now - 10,
                 "exp" => now + 600, "two_factor_enabled" => true, "fva" => [ 0, 0 ] }, signer, "RS256", { kid: kid })
  end

  def verify(env, token = stub_token)
    described_class.new(env: env, cache: ActiveSupport::Cache::MemoryStore.new, http_get: http_get).verify(token)
  end

  it "accepts a stub-signed token in a local production copy's Clerk stub mode" do
    expect(verify(stub_env)).to include("sub" => "user_stub0001", "iss" => LocalDeployment::STUB_CLERK_ISSUER)
    expect(fetched).to eq([ "#{stub_base}/.well-known/jwks.json" ])
  end

  [ "production", "staging", "development", "test", nil ].each do |deployment|
    it "rejects the same stub-signed token, with the same settings, when DEPLOYMENT_ENV is #{deployment.inspect}, before fetching any key" do
      expect(verify(stub_env.merge("DEPLOYMENT_ENV" => deployment).compact)).to be_nil
      expect(fetched).to be_empty
    end
  end

  it "rejects it in a local production copy's real Clerk mode (no LOCAL_CLERK_MODE=stub)" do
    expect(verify(stub_env.except("LOCAL_CLERK_MODE"))).to be_nil
    expect(fetched).to be_empty
  end

  it "rejects any one sign of a stub token outside stub mode: its key id, its issuer, or a key host on .localhost" do
    hosted = { "DEPLOYMENT_ENV" => "production", "CLERK_ISSUER" => "https://clerk.example.com", "CLERK_AUTHORIZED_PARTIES" => staff_origin }
    expect(verify(hosted, stub_token(iss: "https://clerk.example.com"))).to be_nil
    expect(verify(hosted, stub_token(kid: "ins_real_kid", iss: LocalDeployment::STUB_CLERK_ISSUER))).to be_nil
    expect(verify(hosted.merge("CLERK_API_BASE" => stub_base), stub_token(kid: "ins_real_kid", iss: "https://clerk.example.com"))).to be_nil
    expect(fetched).to be_empty
  end

  it "accepts nothing but stub tokens in stub mode" do
    expect(verify(stub_env, stub_token(kid: "ins_real_kid"))).to be_nil
    expect(verify(stub_env, stub_token(iss: "https://other.clerk.accounts.dev"))).to be_nil
    expect(verify(stub_env.merge("CLERK_API_BASE" => "https://api.clerk.com"))).to be_nil
  end

  it "still rejects a token signed with another key in stub mode" do
    expect(verify(stub_env, stub_token(signer: OpenSSL::PKey::RSA.generate(2048)))).to be_nil
  end

  it "keeps ordinary hosted verification unchanged for a real token" do
    hosted = { "DEPLOYMENT_ENV" => "production", "CLERK_ISSUER" => "https://clerk.example.com", "CLERK_AUTHORIZED_PARTIES" => staff_origin }
    real = JWT.encode({ "iss" => "https://clerk.example.com", "sub" => "user_real", "azp" => staff_origin, "iat" => Time.now.to_i,
                        "nbf" => Time.now.to_i - 10, "exp" => Time.now.to_i + 60 }, key, "RS256", { kid: "ins_real_kid" })
    real_jwks = [ JWT::JWK.new(key, kid: "ins_real_kid").export.merge(alg: "RS256").transform_keys(&:to_s) ]
    verifier = described_class.new(env: hosted, cache: ActiveSupport::Cache::MemoryStore.new, http_get: ->(_uri) { [ 200, { "keys" => real_jwks } ] })
    expect(verifier.verify(real)).to include("sub" => "user_real")
  end

  it "has no Ruby code that signs a stub token: only stub_session.py mints them" do
    files = Dir[Rails.root.join("{app,lib,config}/**/*.rb")].map { |path| Pathname(path).relative_path_from(Rails.root).to_s }
    stub_aware = files.select { |path| Rails.root.join(path).read.match?(/STUB_CLERK_ISSUER|STUB_KEY_ID_PREFIX|local-prod-stub/) }
    expect(stub_aware).to contain_exactly("app/services/clerk_token_verifier.rb", "lib/local_deployment.rb")
    expect(files.select { |path| Rails.root.join(path).read.include?("JWT.encode") }).to be_empty
    expect(File.read(Rails.root.parent.join("ops/local-prod/up.sh"))).to include(%(STUB_CLERK_ISSUER="#{LocalDeployment::STUB_CLERK_ISSUER}"))
  end
end
