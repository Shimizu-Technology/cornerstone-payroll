# frozen_string_literal: true

require "rails_helper"
require "webmock/rspec"

# The local Clerk target guard (ops/local-prod, M1.2). Every negative case
# asserts that no mutating request reached Clerk: WebMock records every call,
# and only reads are stubbed except where a write is meant to go through.
RSpec.describe LocalDeployment::ClerkTarget do
  let(:pinned) { "ins_pinnedlocal" }
  let(:host) { "pinned-local-1.clerk.accounts.dev" }
  let(:other_host) { "other-dev-2.clerk.accounts.dev" }
  let(:secret) { "sk_test_pinnedsecret" }
  let(:jwks) { { keys: [ { kid: "ins_key_1", kty: "RSA", alg: "RS256", n: "pinned-modulus", e: "AQAB" } ] } }
  let(:pin_dir) { Dir.mktmpdir("clerk-pin") }
  let(:pin_file) { File.join(pin_dir, "clerk-instance.pin") }
  let(:env) do
    local_env(secret: secret, host: host)
  end

  def publishable(for_host) = "pk_test_#{Base64.strict_encode64("#{for_host}$").delete('=')}"

  def local_env(secret:, host:, issuer_host: host)
    {
      "DEPLOYMENT_ENV" => "local", "CLERK_SECRET_KEY" => secret, "CLERK_PUBLISHABLE_KEY" => publishable(host),
      "CLERK_ISSUER" => "https://#{issuer_host}", "TENANT_ROOT_DOMAIN" => "cornerstone.localhost", "LOCAL_HTTPS_PORT" => "8443"
    }
  end

  def stub_instance(id: pinned, environment: "development", key: secret)
    stub_request(:get, "https://api.clerk.com/v1/instance").with(headers: { "Authorization" => "Bearer #{key}" })
      .to_return(status: 200, body: { id: id, environment_type: environment }.to_json)
  end

  def stub_jwks(backend: jwks, frontend: jwks, frontend_host: host, key: secret)
    stub_request(:get, "https://api.clerk.com/v1/jwks").with(headers: { "Authorization" => "Bearer #{key}" })
      .to_return(status: 200, body: backend.to_json)
    stub_request(:get, "https://#{frontend_host}/.well-known/jwks.json").to_return(status: 200, body: frontend.to_json)
  end

  def post_invitation(with_env, bearer: with_env["CLERK_SECRET_KEY"])
    http = Net::HTTP.new("api.clerk.com", 443)
    http.use_ssl = true
    request = Net::HTTP::Post.new("/v1/invitations")
    request["Authorization"] = "Bearer #{bearer}" if bearer
    request.body = { email_address: "qa-admin+clerk_test@example.com" }.to_json
    StagingOutboundPolicy.http_request!(http, request, env: with_env)
  end

  def expect_no_mutation
    expect(a_request(:post, /clerk/)).not_to have_been_made
    expect(a_request(:patch, /clerk/)).not_to have_been_made
    expect(a_request(:delete, /clerk/)).not_to have_been_made
    expect(a_request(:put, /clerk/)).not_to have_been_made
  end

  before do
    described_class.reset!
    File.write(pin_file, "# operator-approved\ninstance_id=#{pinned}\n")
    allow(described_class).to receive(:pin_path).and_return(pin_file)
  end

  after do
    described_class.reset!
    FileUtils.rm_rf(pin_dir)
  end

  it "lets a write through only with the verified key for the pinned development instance" do
    stub_instance
    stub_jwks
    expect(post_invitation(env)).to be(true)
    expect(described_class.verify!(env: env)).to have_attributes(instance_id: pinned, frontend_host: host,
      secret_sha256: Digest::SHA256.hexdigest(secret))
    # Reads are never held up by the guard, and stub mode never reaches Clerk at all.
    expect(described_class.authorize_request!("api.clerk.com", Net::HTTP::Get.new("/v1/users"), env: env.merge("CLERK_SECRET_KEY" => "sk_test_other"))).to be(true)
  end

  it "refuses a write sent with another key than the one it verified (key A verified, key B sent)" do
    stub_instance
    stub_jwks
    described_class.verify!(env: env)
    expect { post_invitation(env, bearer: "sk_test_keyB") }
      .to raise_error(StagingOutboundPolicy::Blocked, /not the verified CLERK_SECRET_KEY/)
    expect { post_invitation(env, bearer: nil) }.to raise_error(StagingOutboundPolicy::Blocked, /no bearer token/)
    expect_no_mutation
  end

  it "refuses the production instance: a live key, and a development-shaped key whose instance reports production" do
    expect { post_invitation(env.merge("CLERK_SECRET_KEY" => "sk_live_production")) }
      .to raise_error(StagingOutboundPolicy::Blocked, /not a development \(sk_test_\) key/)
    stub_instance(environment: "production")
    stub_jwks
    expect { post_invitation(env) }.to raise_error(StagingOutboundPolicy::Blocked, /not a development instance/)
    expect_no_mutation
  end

  it "refuses a complete, consistent configuration for another development instance" do
    other = local_env(secret: "sk_test_othersecret", host: other_host)
    stub_instance(id: "ins_otherdev", key: "sk_test_othersecret")
    stub_jwks(frontend_host: other_host, key: "sk_test_othersecret")
    expect { post_invitation(other) }.to raise_error(StagingOutboundPolicy::Blocked, /another Clerk instance/)
    expect_no_mutation
  end

  it "refuses a missing pin file, an unapproved one and an attested instance that differs from the pin" do
    stub_instance
    stub_jwks
    File.delete(pin_file)
    expect { post_invitation(env) }.to raise_error(StagingOutboundPolicy::Blocked, /clerk-instance.pin is missing/)
    File.write(pin_file, "# operator setup pending\n")
    expect { post_invitation(env) }.to raise_error(StagingOutboundPolicy::Blocked, /names no approved instance/)
    File.write(pin_file, "instance_id=#{pinned}\n")
    expect { post_invitation(env.merge("CLERK_MFA_ATTESTED_INSTANCE_ID" => "ins_somewhereelse")) }
      .to raise_error(StagingOutboundPolicy::Blocked, /CLERK_MFA_ATTESTED_INSTANCE_ID differs/)
    expect_no_mutation
  end

  it "refuses mixed configuration: a publishable key or issuer from another instance, or differing JWKS" do
    stub_instance
    stub_jwks
    expect { post_invitation(env.merge("CLERK_ISSUER" => "https://#{other_host}")) }
      .to raise_error(StagingOutboundPolicy::Blocked, /CLERK_ISSUER is not/)
    expect { post_invitation(env.merge("CLERK_PUBLISHABLE_KEY" => publishable(other_host))) }
      .to raise_error(StagingOutboundPolicy::Blocked, /CLERK_ISSUER is not/)
    WebMock.reset!
    stub_instance
    stub_jwks(frontend: { keys: [ { kid: "ins_key_1", kty: "RSA", alg: "RS256", n: "another-modulus", e: "AQAB" } ] })
    expect { post_invitation(env) }.to raise_error(StagingOutboundPolicy::Blocked, /JWKS differs/)
    expect_no_mutation
  end

  context "with the real Clerk writers against a mismatched target" do
    let(:organization) { create(:organization) }
    let(:company) { create(:company, organization: organization) }
    let(:admin) { create(:user, company: company, organization: organization, role: :super_admin) }

    around do |example|
      old = ENV.to_h
      # The secret key belongs to another development instance than the pin.
      ENV.update(local_env(secret: "sk_test_othersecret", host: other_host))
      example.run
    ensure
      ENV.replace(old)
    end

    before do
      stub_instance(id: "ins_otherdev", key: "sk_test_othersecret")
      stub_jwks(frontend_host: other_host, key: "sk_test_othersecret")
      # WebMock replaces Net::HTTP after boot, past StagingHttpGuard; make the
      # same guard call it makes on every request.
      allow_any_instance_of(Net::HTTP).to receive(:request).and_wrap_original do |original, request, *args, &block|
        StagingOutboundPolicy.http_request!(original.receiver, request, body: args.first)
        original.call(request, *args, &block)
      end
    end

    # The guard ran (it read the instance) and nothing was written.
    after do
      expect(a_request(:get, "https://api.clerk.com/v1/instance")).to have_been_made.at_least_once
      expect_no_mutation
    end

    it "sends no ClerkInvitationService invitation" do
      result = ClerkInvitationService.new.create_invitation(email: "qa-employee-07+clerk_test@example.com")
      expect(result).not_to include(success: true)
    rescue StagingOutboundPolicy::Blocked
      nil
    end

    it "sends no PayrollInvitation" do
      login = create(:user, company: company, organization: organization, role: :accountant, clerk_id: "pending_#{SecureRandom.uuid}",
        invitation_status: "pending", email: "qa-accountant+clerk_test@example.com")
      begin
        result = PayrollInvitation.new.send_invite(login, redirect_url: "https://payroll.cornerstone.localhost:8443/login", actor: admin)
        expect(result).not_to include(success: true)
      rescue StagingOutboundPolicy::Blocked
        nil
      end
    end

    it "revokes nothing from RevokeEmployeeAppClerkJob" do
      login = create(:user, company: company, organization: organization, clerk_id: "user_employee_1")
      revocation = TenantScope.as_system(reason: "spec") do
        EmployeeAppClerkRevocation.request!(kind: "sessions", target: login.id, organization: organization, company: company,
          source: EmployeeAppClerkRevocation::SOURCE_DEMO_STOP, requested_by: admin, user: login)
      end
      stub_request(:get, %r{\Ahttps://api\.clerk\.com/v1/sessions\?})
        .to_return(status: 200, body: [ { id: "sess_live", user_id: "user_employee_1", status: "active", created_at: 0 } ].to_json)
      begin
        RevokeEmployeeAppClerkJob.perform_now(revocation.id)
      rescue StagingOutboundPolicy::Blocked, RevokeEmployeeAppClerkJob::RevocationFailed
        nil
      end
      expect(revocation.reload.confirmed_at).to be_nil
    end
  end
end
