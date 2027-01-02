# frozen_string_literal: true

require "rails_helper"

RSpec.describe W9TinFingerprint do
  def stub_credential(value)
    allow(Rails.application.credentials).to receive(:[]).and_call_original
    allow(Rails.application.credentials).to receive(:[]).with(:W9_TIN_FINGERPRINT_KEY_V1).and_return(value)
  end

  it "uses the configured credential for its version" do
    stub_credential("synthetic-w9-key")

    expect(described_class.compute("000-12-0001"))
      .to eq(OpenSSL::HMAC.hexdigest("SHA256", "synthetic-w9-key", "000120001"))
  end

  it "derives a stable key in development and test when the credential is absent" do
    stub_credential(nil)

    expect(described_class.key(1)).to eq(Rails.application.key_generator.generate_key("w9-tin-fingerprint-v1", 32))
    expect(described_class.compute("000-12-0001")).to match(/\A[0-9a-f]{64}\z/)
  end

  describe "under RAILS_ENV=production without the credential" do
    # A validated local production copy (ops/local-prod), as up.sh writes it.
    let(:mirror_env) do
      {
        "DEPLOYMENT_ENV" => "local", "RAILS_ENV" => "production", "AUTH_ENABLED" => "true",
        "CLERK_SECRET_KEY" => "sk_test_local", "CLERK_PUBLISHABLE_KEY" => "pk_test_local",
        "CLERK_ISSUER" => "https://example-local-1.clerk.accounts.dev", "ACTIVE_STORAGE_SERVICE" => "local",
        "R2_STORAGE_BACKEND" => "local", "LOCAL_MAIL_CAPTURE_DIR" => "/tmp/local-prod/mail",
        "TENANT_ROOT_DOMAIN" => "cornerstone.localhost", "LOCAL_HTTPS_PORT" => "8443",
        "DATABASE_URL" => "postgres://payroll@127.0.0.1:55432/payroll", "FRONTEND_URL" => "https://payroll.cornerstone.localhost:8443"
      }
    end

    before do
      stub_credential(nil)
      allow(Rails).to receive(:env).and_return(ActiveSupport::EnvironmentInquirer.new("production"))
    end

    it "derives the key for a validated local production copy" do
      expect(described_class.key(1, env: mirror_env)).to eq(Rails.application.key_generator.generate_key("w9-tin-fingerprint-v1", 32))
    end

    {
      "hosted production" => { "DEPLOYMENT_ENV" => "production" },
      "staging" => { "DEPLOYMENT_ENV" => "staging" },
      "a missing deployment configuration" => { "DEPLOYMENT_ENV" => nil },
      "DEPLOYMENT_ENV=local on a hosted platform" => { "RENDER" => "true" }
    }.each do |name, change|
      it "fails closed for #{name}" do
        env = mirror_env.merge(change).compact
        expect { described_class.key(1, env: env) }.to raise_error(KeyError, /version 1 is unavailable/)
      end
    end
  end
end
