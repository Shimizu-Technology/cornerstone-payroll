# frozen_string_literal: true

require "rails_helper"

RSpec.describe Timekeeping::KioskLookupKey do
  let(:credentials) { ActiveSupport::InheritableOptions.new }

  it "keys a digest by purpose, company and value with domain-separated prefixes" do
    code = described_class.digest(purpose: "kiosk-code", company_id: 7, value: "246810")
    expect(code).to match(/\A[0-9a-f]{64}\z/)
    expect(described_class.digest(purpose: "kiosk-code", company_id: 7, value: "246810")).to eq(code)
    expect(described_class.digest(purpose: "kiosk-pin", company_id: 7, value: "246810")).not_to eq(code)
    expect(described_class.digest(purpose: "kiosk-code", company_id: 8, value: "246810")).not_to eq(code)
    expect { described_class.digest(purpose: "kiosk-badge", company_id: 7, value: "1") }.to raise_error(ArgumentError)
  end

  it "uses the configured credential for its version, and only that counts as configured" do
    allow(Rails.application.credentials).to receive(:[]).and_call_original
    allow(Rails.application.credentials).to receive(:[]).with(:TIMEKEEPING_KIOSK_PIN_LOOKUP_KEY_V1).and_return("synthetic-kiosk-key")
    expect(described_class.digest(purpose: "kiosk-code", company_id: 7, value: "1"))
      .to eq(OpenSSL::HMAC.hexdigest("SHA256", "synthetic-kiosk-key", "kiosk-code:7:1"))

    expect(described_class.configured?(1, credentials: credentials)).to be(false)
    credentials[:TIMEKEEPING_KIOSK_PIN_LOOKUP_KEY_V1] = "configured"
    expect(described_class.configured?(1, credentials: credentials)).to be(true)
    expect(described_class.configured?(2, credentials: credentials)).to be(false)
  end

  it "refuses to fall back to a derived key outside development and test" do
    allow(Rails.application.credentials).to receive(:[]).and_call_original
    allow(Rails.application.credentials).to receive(:[]).with(:TIMEKEEPING_KIOSK_PIN_LOOKUP_KEY_V1).and_return(nil)
    allow(Rails).to receive(:env).and_return(ActiveSupport::EnvironmentInquirer.new("production"))
    expect { described_class.digest(purpose: "kiosk-code", company_id: 7, value: "1") }
      .to raise_error(described_class::KeyUnavailable, /version 1 is unavailable/)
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
      allow(Rails.application.credentials).to receive(:[]).and_call_original
      allow(Rails.application.credentials).to receive(:[]).with(:TIMEKEEPING_KIOSK_PIN_LOOKUP_KEY_V1).and_return(nil)
      allow(Rails).to receive(:env).and_return(ActiveSupport::EnvironmentInquirer.new("production"))
    end

    it "derives the key from secret_key_base for a validated local production copy" do
      expect(LocalDeployment.validate!(env: mirror_env)).to be(true)
      expect(described_class.key(1, env: mirror_env)).to eq(Rails.application.key_generator.generate_key("timekeeping-kiosk-lookup-v1", 32))
      expect(described_class.configured?(1, credentials: credentials)).to be(false)
    end

    {
      "hosted production" => { "DEPLOYMENT_ENV" => "production" },
      "staging" => { "DEPLOYMENT_ENV" => "staging" },
      "a missing deployment configuration" => { "DEPLOYMENT_ENV" => nil },
      "DEPLOYMENT_ENV=local on a hosted platform" => { "RENDER" => "true" }
    }.each do |name, change|
      it "raises KeyUnavailable for #{name}" do
        env = mirror_env.merge(change).compact
        expect { described_class.key(1, env: env) }.to raise_error(described_class::KeyUnavailable, /version 1 is unavailable/)
      end
    end
  end

  describe ".required_versions" do
    let(:organization) { create(:organization) }
    let(:company) do
      create(:company, organization: organization, name: "Lookup Key Demo", payroll_environment: "live", demo: true,
        subdomain_slug: "lookup-key-#{SecureRandom.hex(3)}",
        test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "lookup-key" })
    end
    let(:admin) { create(:user, role: :super_admin, organization: organization, company: company) }

    it "needs the current version as soon as the switch is on, before any device" do
      expect(described_class.required_versions).to eq([])

      TenantScope.with_company(company.id) do
        ModuleSwitch.turn_on_for_demo!(company, Timekeeping::Kiosk::SWITCH_KEY, actor: admin, expected_id: nil)
      end
      expect(TenantScope.as_system(reason: "spec") { TimekeepingKioskDevice.count }).to eq(0)
      expect(described_class.required_versions).to eq([ 1 ])
    end

    it "keeps every recent lock event version after the switch is paused and every device is revoked" do
      auth = ->(_locked) { admin }
      kiosk = Timekeeping::Kiosk.new
      device_id = TenantScope.with_company(company.id) do
        ModuleSwitch.turn_on_for_demo!(company, Timekeeping::Kiosk::SWITCH_KEY, actor: admin, expected_id: nil)
        site_id = Timekeeping::Assignments.new.create_site!(company: company, params: { name: "Clinic" }, authorize: auth)[:id]
        kiosk.create_device!(company: company, site_id: site_id, name: "Desk", authorize: auth)[:device][:id]
      end
      expect(described_class.required_versions).to eq([ 1 ])

      TenantScope.with_company(company.id) do
        TimekeepingKioskLockEvent.create!(company_id: company.id, kiosk_device_id: device_id, kind: "failure", scope: "device",
          code_digest: "c" * 64, code_digest_key_version: 2, occurred_at: 2.hours.ago)
        TimekeepingKioskLockEvent.create!(company_id: company.id, kiosk_device_id: device_id, kind: "failure", scope: "device",
          code_digest: "d" * 64, code_digest_key_version: 3, occurred_at: 25.hours.ago)
      end
      expect(described_class.required_versions).to eq([ 1, 2 ])

      TenantScope.with_company(company.id) do
        kiosk.revoke_device!(company: company, device_id: device_id, authorize: auth)
        open_switch = CompanyModuleSwitch.open.find_by!(company: company, key: Timekeeping::Kiosk::SWITCH_KEY)
        ModuleSwitch.turn_off!(company, Timekeeping::Kiosk::SWITCH_KEY, actor: admin, expected_id: open_switch.id, reason: "Pause")
      end
      expect(described_class.required_versions).to eq([ 1, 2 ])
      expect(described_class.required_versions(now: 3.days.from_now)).to eq([])
    end
  end
end
