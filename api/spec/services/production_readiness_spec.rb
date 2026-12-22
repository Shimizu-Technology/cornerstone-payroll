# frozen_string_literal: true

require "rails_helper"
require "ostruct"

RSpec.describe ProductionReadiness do
  class FakeSolidQueueAdapter; end

  let(:environment) { ActiveSupport::EnvironmentInquirer.new("production") }
  let(:clerk_issuer) { "https://clerk.example.com" }
  let(:signing_key) { OpenSSL::PKey::RSA.generate(2048) }
  let(:jwk) { JWT::JWK.new(signing_key) }
  let(:sample_claims) do
    { iss: clerk_issuer, azp: "https://payroll.example.com", sid: "sess_readiness", sub: "user_readiness",
      iat: Time.current.to_i, exp: 1.minute.from_now.to_i, two_factor_enabled: true }
  end
  let(:encryption) do
    Struct.new(:primary_key, :deterministic_key, :key_derivation_salt).new("primary", "deterministic", "salt")
  end
  let(:config) do
    OpenStruct.new(
      force_ssl: true,
      assume_ssl: true,
      active_storage: OpenStruct.new(service: :r2),
      cache_store: :solid_cache_store,
      action_dispatch: OpenStruct.new(trusted_proxies: [ IPAddr.new("10.0.0.0/8") ]),
      active_record: OpenStruct.new(encryption: encryption)
    )
  end
  let(:env) do
    {
      "AUTH_ENABLED" => "true",
      "REQUIRE_MFA" => "true",
      "CLERK_MFA_ATTESTED_INSTANCE_ID" => "ins_live",
      "CLERK_MFA_EVIDENCE_REF" => "security-evidence/cornerstone-mfa-cutover-2026-09-14",
      "CORS_ORIGINS" => "https://payroll.example.com",
      "FRONTEND_URL" => "https://payroll.example.com",
      "CLERK_PUBLISHABLE_KEY" => "pk_live_publishable",
      "CLERK_SECRET_KEY" => "sk_live_secret",
      "CLERK_ISSUER" => clerk_issuer,
      "CLERK_AUTHORIZED_PARTIES" => "https://payroll.example.com",
      "R2_ACCESS_KEY_ID" => "r2-access",
      "R2_SECRET_ACCESS_KEY" => "r2-secret",
      "R2_ACCOUNT_ID" => "r2-account",
      "R2_BUCKET_NAME" => "payroll-documents",
      "RESEND_API_KEY" => "re_secret",
      "RESEND_FROM_EMAIL" => "direct@example.com",
      "MAILER_FROM_EMAIL" => "payroll@example.com"
    }
  end
  let(:connection) { instance_double(ActiveRecord::ConnectionAdapters::AbstractAdapter, select_value: 1) }
  let(:record_class) { class_double(ActiveRecord::Base, connection: connection) }
  let(:cache) do
    Class.new do
      attr_reader :values, :deleted

      def initialize
        @values = {}
        @deleted = []
      end

      def write(key, value, **)
        values[key] = value
      end

      def read(key)
        values[key]
      end

      def delete(key)
        deleted << key
        values.delete(key)
      end
    end.new
  end
  let(:worker_metadata) { [ { "queues" => "default,solid_queue_recurring,employee" }, { "queues" => "tax_documents" } ] }
  let(:queue_relation) { instance_double(ActiveRecord::Relation, exists?: true, pluck: worker_metadata) }
  let(:queue_process) { class_double(SolidQueue::Process, where: queue_relation) }
  let(:encryption_credentials) { ActiveSupport::InheritableOptions.new }
  let(:encrypted_data_probe) { -> { true } }
  let(:tax_configuration_valid) { -> { true } }
  let(:storage) do
    Class.new do
      attr_reader :objects, :deleted

      def initialize
        @objects = {}
        @deleted = []
      end

      def upload(key, data, content_type:)
        raise "wrong content type" unless content_type == "text/plain"

        objects[key] = data.read
      end

      def download(key)
        objects[key]
      end

      def delete(key)
        deleted << key
        objects.delete(key)
      end
    end.new
  end
  let(:http_get) do
    lambda do |uri, _token|
      case uri.host
      when "api.resend.com"
        [ 200, { "data" => [ { "name" => "example.com", "status" => "verified", "capabilities" => { "sending" => "enabled" } } ] } ]
      when "api.clerk.com"
        [ 200, { "id" => "ins_live" } ]
      when "clerk.example.com"
        [ 200, { "keys" => [ jwk.export.deep_stringify_keys ] } ]
      else
        raise "unexpected host"
      end
    end
  end

  subject(:readiness) do
    described_class.new(
      env: env,
      environment: environment,
      config: config,
      primary_record: record_class,
      cache: cache,
      cache_record: record_class,
      queue_record: record_class,
      queue_process: queue_process,
      cable_record: record_class,
      job_adapter: FakeSolidQueueAdapter.new,
      cable_adapter: "solid_cable",
      storage_factory: -> { storage },
      time_sources: -> { [] },
      encryption_credentials: encryption_credentials,
      encrypted_data_probe: encrypted_data_probe,
      tax_configuration_valid: tax_configuration_valid,
      tax_year_readiness: -> { { warnings: [] } },
      http_get: http_get
    )
  end

  before do
    allow(DatabaseMigrationStatus).to receive(:current?).and_return(true)
  end

  def with_sample_token(claims: sample_claims, key: signing_key)
    Tempfile.create("clerk-readiness") do |file|
      file.write(JWT.encode(claims, key, "RS256", kid: jwk.kid))
      file.flush
      env["CLERK_MFA_SAMPLE_TOKEN_FILE"] = file.path
      yield
    end
  ensure
    env.delete("CLERK_MFA_SAMPLE_TOKEN_FILE")
  end

  it "checks real open pay-period tax years in strict guard mode", :rls do
    TenantScope.as_system(reason: "Create readiness fixture") do
      create(:pay_period, start_date: Date.new(2070, 1, 1), end_date: Date.new(2070, 1, 14),
        pay_date: Date.new(2070, 1, 17), status: "draft")
    end

    report = described_class.new(env: env, environment: environment, config: config,
      time_sources: -> { [] }, tax_configuration_valid: -> { true }).run(live: false)
    expect(report.failures.map(&:name)).to include("2070 payroll tax tables are verified")
  end

  describe "kiosk lookup keys" do
    let(:check_name) { "timekeeping kiosk lookup keys are configured for every version in use" }
    let(:kiosk_credentials) { ActiveSupport::InheritableOptions.new }

    def kiosk_readiness(versions)
      described_class.new(env: env, environment: environment, config: config, time_sources: -> { [] },
        tax_configuration_valid: -> { true }, tax_year_readiness: -> { { warnings: [] } },
        kiosk_lookup_key_versions: -> { versions }, kiosk_lookup_credentials: kiosk_credentials).run(live: false)
    end

    it "passes while no company uses a kiosk" do
      expect(kiosk_readiness([]).failures.map(&:name)).not_to include(check_name)
    end

    it "fails when a number + PIN company has the kiosk on and the current lookup key is missing" do
      expect(kiosk_readiness([ Timekeeping::KioskLookupKey::CURRENT_VERSION ]).failures.map(&:name)).to include(check_name)

      kiosk_credentials[:TIMEKEEPING_KIOSK_PIN_LOOKUP_KEY_V1] = "configured-v1"
      expect(kiosk_readiness([ 1 ]).failures.map(&:name)).not_to include(check_name)
      expect(kiosk_readiness([ 1, 2 ]).failures.map(&:name)).to include(check_name)
    end

    it "reads the real kiosk state by default: the switch alone needs the key, and recent lock events keep needing it", :rls do
      organization = create(:organization)
      company = create(:company, organization: organization, name: "Readiness Kiosk Demo", payroll_environment: "live", demo: true,
        subdomain_slug: "readiness-kiosk-#{SecureRandom.hex(3)}",
        test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "readiness-kiosk" })
      admin = create(:user, role: :super_admin, organization: organization, company: company)
      auth = ->(_locked) { admin }
      default_report = lambda do
        described_class.new(env: env, environment: environment, config: config, time_sources: -> { [] },
          tax_configuration_valid: -> { true }, tax_year_readiness: -> { { warnings: [] } },
          kiosk_lookup_credentials: kiosk_credentials).run(live: false)
      end
      expect(default_report.call.failures.map(&:name)).not_to include(check_name)

      # Switch on with no device yet.
      TenantScope.with_company(company.id) do
        ModuleSwitch.turn_on_for_demo!(company, Timekeeping::Kiosk::SWITCH_KEY, actor: admin, expected_id: nil)
      end
      expect(Timekeeping::KioskLookupKey.required_versions).to eq([ 1 ])
      expect(default_report.call.failures.map(&:name)).to include(check_name)

      # A recent lock event still needs its key after revocation and a pause.
      kiosk = Timekeeping::Kiosk.new
      TenantScope.with_company(company.id) do
        site_id = Timekeeping::Assignments.new.create_site!(company: company, params: { name: "Clinic" }, authorize: auth)[:id]
        device_id = kiosk.create_device!(company: company, site_id: site_id, name: "Desk", authorize: auth)[:device][:id]
        TimekeepingKioskLockEvent.create!(company_id: company.id, kiosk_device_id: device_id, kind: "failure", scope: "device",
          code_digest: "e" * 64, code_digest_key_version: 1, occurred_at: 1.hour.ago)
        kiosk.revoke_device!(company: company, device_id: device_id, authorize: auth)
        open_switch = CompanyModuleSwitch.open.find_by!(company: company, key: Timekeeping::Kiosk::SWITCH_KEY)
        ModuleSwitch.turn_off!(company, Timekeeping::Kiosk::SWITCH_KEY, actor: admin, expected_id: open_switch.id, reason: "Pause")
      end
      expect(Timekeeping::KioskLookupKey.required_versions).to eq([ 1 ])
      expect(default_report.call.failures.map(&:name)).to include(check_name)
    end

    it "fails when an active credential's PIN uses a key version that isn't configured", :rls do
      organization = create(:organization)
      company = create(:company, organization: organization, name: "Readiness PIN Demo", payroll_environment: "live", demo: true,
        subdomain_slug: "readiness-pin-#{SecureRandom.hex(3)}",
        test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "readiness-pin" })
      admin = create(:user, role: :super_admin, organization: organization, company: company)
      employee = TenantScope.with_company(company.id) { create(:employee, company: company, department: nil) }
      default_report = lambda do
        described_class.new(env: env, environment: environment, config: config, time_sources: -> { [] },
          tax_configuration_valid: -> { true }, tax_year_readiness: -> { { warnings: [] } },
          kiosk_lookup_credentials: kiosk_credentials).run(live: false)
      end
      kiosk_credentials[:TIMEKEEPING_KIOSK_PIN_LOOKUP_KEY_V1] = "configured-v1"

      # A PIN issued under version 2, with the switch already off.
      TenantScope.with_company(company.id) do
        subject = TimekeepingClockSubject.create!(company: company, employee: employee, subject_kind: "employee")
        TimekeepingKioskWorkerCredential.create!(company: company, clock_subject: subject, employee: employee, worker_code: "1001",
          pin_verifier: Timekeeping::KioskPinVerifier.hash_pin("482916"), status: "active", configured_by_user: admin,
          configured_at: Time.current, pin_lookup_digest: "f" * 64, pin_lookup_key_version: 2)
      end
      expect(Timekeeping::KioskLookupKey.required_versions).to eq([ 1, 2 ])
      expect(default_report.call.failures.map(&:name)).to include(check_name)

      kiosk_credentials[:TIMEKEEPING_KIOSK_PIN_LOOKUP_KEY_V2] = "configured-v2"
      expect(default_report.call.failures.map(&:name)).not_to include(check_name)
    end
  end

  it "checks runtime role and the staged policy phase when RLS is configured" do
    env["RLS_CONTEXT_GUARD_MODE"] = "raise"
    env["RLS_DATABASE_URL"] = "postgres://payroll_app@localhost/test"
    allow(record_class).to receive(:connection_pool).and_return(ActiveRecord::Base.connection_pool)

    results = readiness.run(live: true).checks.to_h { |check| [ check.name, check.passed ] }
    expect(results).to include(
      "RLS runtime role and kill switch privileges" => false,
      "RLS policy installation matches the selected phase" => true,
      "Cross-company login link decision is a restricted SECURITY DEFINER function" => true,
      "Audit logs are append-only with a restricted SECURITY DEFINER rehome function" => true,
      "Company organization moves are limited to the rehome function" => true
    )
    env["RLS_EXPECT_ENFORCED"] = "true"
    expect(readiness.run(live: true).failures.map(&:name)).to include("RLS policy installation matches the selected phase")

    allow(RlsDatabase).to receive(:audit_logs_append_only_ready?).and_return(false)
    expect(readiness.run(live: true).failures.map(&:name)).to include(
      "Audit logs are append-only with a restricted SECURITY DEFINER rehome function"
    )

    allow(RlsDatabase).to receive(:company_move_guard_ready?).and_return(false)
    expect(readiness.run(live: true).failures.map(&:name)).to include(
      "Company organization moves are limited to the rehome function"
    )
  end

  it "accepts the enforced phase only with every table forced and the kill switch off" do
    env["RLS_CONTEXT_GUARD_MODE"] = "raise"
    env["RLS_DATABASE_URL"] = "postgres://payroll_app@localhost/test"
    env["RLS_EXPECT_ENFORCED"] = "true"
    allow(record_class).to receive(:connection_pool).and_return(ActiveRecord::Base.connection_pool)
    connection = ActiveRecord::Base.connection
    RlsEnforcement.enforce!(connection, RlsEnforcement.ordered_tables, out: StringIO.new)
    rls_results = -> { readiness.run(live: true).checks.to_h { |check| [ check.name, check.passed ] }.slice(
      "RLS policy installation matches the selected phase", "RLS kill switch is off"
    ) }

    expect(rls_results.call).to eq("RLS policy installation matches the selected phase" => true, "RLS kill switch is off" => true)
    connection.execute("UPDATE #{RlsDatabase::SWITCH} SET bypass_enabled = true WHERE singleton")
    expect(rls_results.call).to include("RLS kill switch is off" => false)
    connection.execute("ALTER TABLE employees NO FORCE ROW LEVEL SECURITY")
    expect(rls_results.call).to include("RLS policy installation matches the selected phase" => false)
  end

  it "passes effective configuration and every safe live dependency probe" do
    report = with_sample_token { readiness.run(live: true) }

    expect(report).to be_passed
    expect(report.checks.length).to eq(44)
    expect(cache.values).to be_empty
    expect(cache.deleted.length).to eq(1)
    expect(storage.objects).to be_empty
    expect(storage.deleted.length).to eq(1)
    expect(queue_process).to have_received(:where).with(kind: "Worker", last_heartbeat_at: instance_of(Range)).twice
  end

  describe "the Clerk session claim probe" do
    let(:check_name) { "Clerk session token includes the MFA enrollment claim" }

    it "requires a sample while MFA enforcement is enabled" do
      expect(readiness.run(live: true).failures.map(&:name)).to include(check_name)

      env["REQUIRE_MFA"] = "false"
      expect(readiness.run(live: true).failures.map(&:name)).not_to include(check_name)
    end

    it "fails for a signed session token without a boolean enrollment claim" do
      with_sample_token(claims: sample_claims.except(:two_factor_enabled)) do
        expect(readiness.run(live: true).failures.map(&:name)).to include(check_name)
      end

      with_sample_token(claims: sample_claims.merge(two_factor_enabled: "true")) do
        expect(readiness.run(live: true).failures.map(&:name)).to include(check_name)
      end
    end

    it "accepts false as evidence the template supplies the claim for an unenrolled user" do
      with_sample_token(claims: sample_claims.merge(two_factor_enabled: false)) do
        expect(readiness.run(live: true).failures.map(&:name)).not_to include(check_name)
      end
    end

    it "accepts a recently issued sample that expired while earlier probes ran" do
      with_sample_token(claims: sample_claims.merge(iat: 2.minutes.ago.to_i, exp: 1.minute.ago.to_i)) do
        expect(readiness.run(live: true).failures.map(&:name)).not_to include(check_name)
      end
    end

    it "does not accept an old, undated or incorrectly signed sample" do
      with_sample_token(claims: sample_claims.merge(iat: 20.minutes.ago.to_i, exp: 19.minutes.ago.to_i)) do
        expect(readiness.run(live: true).failures.map(&:name)).to include(check_name)
      end

      with_sample_token(claims: sample_claims.merge(iat: 20.minutes.ago.to_i)) do
        expect(readiness.run(live: true).failures.map(&:name)).to include(check_name)
      end

      with_sample_token(claims: sample_claims.except(:iat)) do
        expect(readiness.run(live: true).failures.map(&:name)).to include(check_name)
      end

      with_sample_token(key: OpenSSL::PKey::RSA.generate(2048)) do
        expect(readiness.run(live: true).failures.map(&:name)).to include(check_name)
      end
    end
  end

  describe "the pre-flip MFA claim probe" do
    let(:existing_check_name) { "Clerk session token includes the MFA enrollment claim" }
    let(:pre_flip_check_name) { "Pre-flip MFA check: Clerk session token includes boolean two_factor_enabled claim" }

    it "validates the sample token even while REQUIRE_MFA is false or unset" do
      [ "false", nil ].each do |flag|
        if flag.nil?
          env.delete("REQUIRE_MFA")
        else
          env["REQUIRE_MFA"] = flag
        end

        # Intentionally-off MFA reports the probe as an advisory WARN, not a FAIL.
        report_without_sample = readiness.run(live: true)
        expect(report_without_sample.warnings.map(&:name)).to include(pre_flip_check_name)
        expect(report_without_sample.failures.map(&:name)).not_to include(pre_flip_check_name, existing_check_name)

        with_sample_token(claims: sample_claims.merge(two_factor_enabled: true)) do
          report = readiness.run(live: true)
          expect(report.checks.find { |check| check.name == pre_flip_check_name }.passed).to be(true)
        end

        with_sample_token(claims: sample_claims.merge(two_factor_enabled: false)) do
          report = readiness.run(live: true)
          expect(report.checks.find { |check| check.name == pre_flip_check_name }.passed).to be(true)
        end
      end
    end

    it "fails before flipping when the sample token omits two_factor_enabled or sends a non-boolean value" do
      env["REQUIRE_MFA"] = "false"

      [
        sample_claims.except(:two_factor_enabled),
        sample_claims.merge(two_factor_enabled: nil),
        sample_claims.merge(two_factor_enabled: "true"),
        sample_claims.merge(two_factor_enabled: "false"),
        sample_claims.merge(two_factor_enabled: 1)
      ].each do |claims|
        with_sample_token(claims: claims) do
          report = readiness.run(live: true)
          expect(report.warnings.map(&:name)).to include(pre_flip_check_name)
          expect(report.failures.map(&:name)).not_to include(pre_flip_check_name, existing_check_name)
        end
      end
    end

    it "rejects an old, undated, sid-less, or wrongly signed sample token before flipping" do
      env["REQUIRE_MFA"] = "false"

      with_sample_token(claims: sample_claims.merge(iat: 20.minutes.ago.to_i, exp: 19.minutes.ago.to_i)) do
        expect(readiness.run(live: true).warnings.map(&:name)).to include(pre_flip_check_name)
      end

      with_sample_token(claims: sample_claims.except(:iat)) do
        expect(readiness.run(live: true).warnings.map(&:name)).to include(pre_flip_check_name)
      end

      with_sample_token(claims: sample_claims.except(:sid)) do
        expect(readiness.run(live: true).warnings.map(&:name)).to include(pre_flip_check_name)
      end

      with_sample_token(key: OpenSSL::PKey::RSA.generate(2048)) do
        expect(readiness.run(live: true).warnings.map(&:name)).to include(pre_flip_check_name)
      end
    end

    it "accepts a recently issued sample that expired while earlier probes ran before flipping" do
      env["REQUIRE_MFA"] = "false"

      with_sample_token(claims: sample_claims.merge(iat: 2.minutes.ago.to_i, exp: 1.minute.ago.to_i)) do
        report = readiness.run(live: true)
        expect(report.checks.find { |check| check.name == pre_flip_check_name }.status).to eq("PASS")
      end
    end

    it "shares the JWKS lookup within a single readiness run when REQUIRE_MFA is enabled" do
      jwks_requests = 0
      allow(http_get).to receive(:call).and_wrap_original do |original, uri, token|
        jwks_requests += 1 if uri.host == "clerk.example.com"
        original.call(uri, token)
      end

      report = with_sample_token { readiness.run(live: true) }

      expect(report).to be_passed
      expect(jwks_requests).to eq(1)
    end
  end

  [
    { "WEB_CONCURRENCY" => "2" },
    { "APP_PROCESS_ROLE" => "payroll_web" },
    { "APP_PROCESS_ROLE" => "employee_web" }
  ].each do |settings|
    it "requires a configured shared rate-limit store with #{settings.inspect}" do
      env.merge!(settings)
      name = "shared rate-limit store is configured for split or multi-worker web"
      expect(readiness.run(live: false).failures.map(&:name)).to include(name)

      env["RACK_ATTACK_REDIS_URL"] = "http://wrong-scheme.example"
      expect(readiness.run(live: false).failures.map(&:name)).to include(name)

      env["RACK_ATTACK_REDIS_URL"] = "rediss://cache.example:6379"
      expect(readiness.run(live: false).failures.map(&:name)).not_to include(name)
    end
  end

  it "can run configuration-only checks outside a live release" do
    expect(http_get).not_to receive(:call)

    report = readiness.run(live: false)

    expect(report).to be_passed
    expect(report.checks.length).to eq(30)
  end

  it "checks payroll_web mounts the emailed W-4 link routes on fixed paths, as it does the W-9 ones" do
    name = "payroll_web: employee W-4 link routes are mounted on fixed paths"
    env["APP_PROCESS_ROLE"] = "payroll_web"
    env["RACK_ATTACK_REDIS_URL"] = "rediss://cache.example:6379"
    allow(readiness).to receive(:process_role).and_return(-> { ProcessRole::PAYROLL_WEB })
    paths = ProcessRole::PUBLIC_W9_ROUTES + ProcessRole::PUBLIC_W4_ROUTES
    allow(readiness).to receive(:route_paths).and_return(-> { paths })
    expect(readiness.run(live: false).failures.map(&:name)).not_to include(name)

    paths = ProcessRole::PUBLIC_W9_ROUTES + ProcessRole::PUBLIC_W4_ROUTES - [ "/api/v1/public/w4_invites/sign" ]
    expect(readiness.run(live: false).failures.map(&:name)).to include(name)
  end

  it "warns when a process runs the RLS guard in raise mode on the default process role" do
    name = "APP_PROCESS_ROLE is set where the RLS guard runs in raise mode"
    expect(readiness.run(live: false).checks.map(&:name)).not_to include(name)

    env["RLS_CONTEXT_GUARD_MODE"] = "raise"
    report = readiness.run(live: false)
    expect(report.warnings.map(&:name)).to include(name)
    expect(report.as_json[:checks]).to include(a_hash_including(name: name, passed: false, advisory: true, status: "WARN"))
    detail = report.checks.find { |check| check.name == name }.detail
    expect(detail).to include("employee_web on the employee service", "payroll_web or all on the payroll web service and worker")

    env["APP_PROCESS_ROLE"] = "payroll_web"
    expect(readiness.run(live: false).warnings.map(&:name)).not_to include(name)
  end

  describe "Sentry error tracking" do
    let(:name) { "Sentry error tracking is configured" }
    let(:synthetic_dsn) { "https://publickey@o0.ingest.example.invalid/1" }

    it "warns, without failing, when SENTRY_DSN is missing in production" do
      [ nil, "", "   " ].each do |value|
        env["SENTRY_DSN"] = value
        report = readiness.run(live: false)

        expect(report).to be_passed
        expect(report.warnings.map(&:name)).to include(name)
        expect(report.as_json[:checks]).to include(a_hash_including(name: name, status: "WARN", detail: a_string_including("Set SENTRY_DSN")))
      end
    end

    it "passes when SENTRY_DSN is set and never reports the DSN" do
      env["SENTRY_DSN"] = synthetic_dsn
      report = readiness.run(live: false)

      expect(report.as_json[:checks]).to include(a_hash_including(name: name, passed: true, status: "PASS", detail: "configured"))
      expect(report.as_json.to_json).not_to include(synthetic_dsn)
    end

    it "warns for a local production copy, where Sentry stays off even with a DSN" do
      env["SENTRY_DSN"] = synthetic_dsn
      env["DEPLOYMENT_ENV"] = "local"

      expect(readiness.run(live: false).warnings.map(&:name)).to include(name)
    end
  end

  describe "the tax_documents queue" do
    let(:name) { "a Solid Queue worker polls the tax_documents queue" }

    def run_with(live_tax_active:)
      described_class.new(
        env: env, environment: environment, config: config, primary_record: record_class, cache: cache,
        cache_record: record_class, queue_record: record_class, queue_process: queue_process, cable_record: record_class,
        job_adapter: FakeSolidQueueAdapter.new, cable_adapter: "solid_cable", storage_factory: -> { storage },
        time_sources: -> { [] }, encryption_credentials: encryption_credentials, encrypted_data_probe: encrypted_data_probe,
        tax_configuration_valid: tax_configuration_valid, tax_year_readiness: -> { { warnings: [] } },
        live_tax_practice_active: live_tax_active, http_get: http_get
      ).run(live: true).checks.find { |check| check.name == name }
    end

    it "passes when a live worker polls tax_documents, directly or by wildcard" do
      expect(run_with(live_tax_active: -> { false }).status).to eq("PASS")

      worker_metadata.replace([ { "queues" => "default,tax_*" } ])
      expect(run_with(live_tax_active: -> { true }).status).to eq("PASS")
      worker_metadata.replace([ { "queues" => "*" } ])
      expect(run_with(live_tax_active: -> { true }).status).to eq("PASS")
    end

    it "fails, whatever the Tax state, when reading the workers raises" do
      allow(queue_relation).to receive(:pluck).and_raise(ActiveRecord::ConnectionNotEstablished)

      check = run_with(live_tax_active: -> { false })
      expect([ check.status, check.detail ]).to eq([ "FAIL", "ActiveRecord::ConnectionNotEstablished while verifying" ])
    end

    it "warns while no live organization has Tax Practice on, and fails once one does" do
      worker_metadata.replace([ { "queues" => "default,solid_queue_recurring,employee" }, { "queues" => "ocr" }, {} ])

      expect(run_with(live_tax_active: -> { false }).status).to eq("WARN")
      expect(run_with(live_tax_active: -> { true }).status).to eq("FAIL")
      expect(run_with(live_tax_active: -> { raise "switch lookup failed" }).status).to eq("FAIL")
    end
  end

  it "warns when the Resend webhook secret is blank or malformed and reports only its format" do
    name = "Resend webhook signing secret is configured"
    [ "", "fixture-signing-value", "whsec_" ].each do |secret|
      env["RESEND_WEBHOOK_SECRET"] = secret
      report = readiness.run(live: false)

      expect(report).to be_passed
      expect(report.warnings.map(&:name)).to include(name)
      expect(report.as_json[:checks]).to include(a_hash_including(name: name, passed: false, advisory: true, status: "WARN", detail: a_string_including("starts with whsec_")))
    end

    env["RESEND_WEBHOOK_SECRET"] = "whsec_fixture-signing-value"
    report = readiness.run(live: false)
    evidence = report.as_json
    expect(report.warnings.map(&:name)).not_to include(name)
    expect(evidence[:checks]).to include(a_hash_including(name: name, passed: true, advisory: true, status: "PASS"))
    expect(evidence.to_json).not_to include(env.fetch("RESEND_WEBHOOK_SECRET"))
  end

  it "fails closed when complete production encryption sources conflict" do
    encryption_credentials[:active_record_encryption] = ActiveSupport::InheritableOptions.new(
      primary_key: "credential-primary",
      deterministic_key: "credential-deterministic",
      key_derivation_salt: "credential-salt"
    )
    env.merge!(
      "ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY" => "environment-primary",
      "ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY" => "environment-deterministic",
      "ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT" => "environment-salt"
    )

    report = readiness.run(live: false)

    expect(report.failures.map(&:name)).to include("Active Record encryption sources do not conflict")
  end

  it "fails closed when persisted ciphertext cannot be decrypted" do
    allow(encrypted_data_probe).to receive(:call)
      .and_raise(ActiveRecord::Encryption::Errors::Decryption)

    report = readiness.run(live: true)

    failure = report.failures.find { |check| check.name == "persisted encrypted data can be decrypted" }
    expect(failure.detail).to eq("ActiveRecord::Encryption::Errors::Decryption while verifying")
  end

  it "fails closed for non-production Clerk keys and unsafe wildcard origins" do
    env["CLERK_SECRET_KEY"] = "sk_test_secret"
    env["CORS_ORIGINS"] = "*"

    report = readiness.run(live: false)

    expect(report.failures.map(&:name)).to contain_exactly(
      "allowed frontend origins are explicit production HTTPS origins",
      "production Clerk keys are configured"
    )
  end

  it "fails closed when CLERK_AUTHORIZED_PARTIES is unset or blank in production" do
    [ nil, "", "   " ].each do |value|
      if value.nil?
        env.delete("CLERK_AUTHORIZED_PARTIES")
      else
        env["CLERK_AUTHORIZED_PARTIES"] = value
      end

      report = readiness.run(live: false)

      expect(report.failures.map(&:name)).to include(
        "Clerk authorized parties are explicit production HTTPS origins"
      )
    end
  end

  it "rejects invalid, wildcard, HTTP, path, or non-standard-port CLERK_AUTHORIZED_PARTIES values" do
    [
      "*",
      "http://payroll.example.com",
      "https://payroll.example.com/admin",
      "https://payroll.example.com:8443",
      "https://payroll.example.com, http://insecure.example.com"
    ].each do |value|
      env["CLERK_AUTHORIZED_PARTIES"] = value

      report = readiness.run(live: false)

      expect(report.failures.map(&:name)).to include(
        "Clerk authorized parties are explicit production HTTPS origins"
      )
    end
  end

  it "accepts multiple explicit HTTPS origins in CLERK_AUTHORIZED_PARTIES including mixed-case and default :443" do
    env["CLERK_AUTHORIZED_PARTIES"] = "https://Payroll.Shimizu-Technology.com:443, https://mosa.shimizu-technology.com"

    report = readiness.run(live: false)

    expect(report).to be_passed
  end

  it "reports live production Clerk keys and authorized parties passing when REQUIRE_MFA is false, with MFA attestation an advisory WARN" do
    env["REQUIRE_MFA"] = "false"

    report = readiness.run(live: false)

    expect(report.checks.find { |check| check.name == "production Clerk keys are configured" }.passed).to be(true)
    expect(report.checks.find { |check| check.name == "Clerk authorized parties are explicit production HTTPS origins" }.passed).to be(true)
    expect(report).to be_passed
    expect(report.warnings.map(&:name).grep(/MFA/)).to contain_exactly("MFA enforcement has instance-bound evidence")
  end

  it "shares runtime MFA switch parsing: attestation is a FAIL when on and a WARN when off" do
    env["REQUIRE_MFA"] = "on"
    expect(readiness.run(live: false)).to be_passed
    env.delete("CLERK_MFA_EVIDENCE_REF")
    expect(readiness.run(live: false).failures.map(&:name)).to contain_exactly("MFA enforcement has instance-bound evidence")

    env.delete("REQUIRE_MFA")
    report = readiness.run(live: false)
    expect(report).to be_passed
    expect(report.warnings.map(&:name).grep(/MFA/)).to contain_exactly("MFA enforcement has instance-bound evidence")
  end

  describe "while MFA is intentionally off (REQUIRE_MFA unset, pending the Clerk Pro rollout)" do
    let(:mfa_check_names) do
      [ "MFA enforcement has instance-bound evidence", "Clerk Backend API accepts the configured key and matches MFA evidence",
        "Pre-flip MFA check: Clerk session token includes boolean two_factor_enabled claim" ]
    end

    before do
      %w[REQUIRE_MFA CLERK_MFA_ATTESTED_INSTANCE_ID CLERK_MFA_EVIDENCE_REF].each { |key| env.delete(key) }
    end

    it "reports the MFA checks as advisory WARNs that say why, and passes" do
      report = readiness.run(live: true)

      expect(report).to be_passed
      mfa_warnings = report.warnings.select { |check| check.name.include?("MFA") }
      expect(mfa_warnings.map(&:name)).to match_array(mfa_check_names)
      mfa_warnings.each do |check|
        expect(check.status).to eq("WARN")
        expect(check.detail).to include("MFA is intentionally off", "pending the Clerk Pro rollout", "REQUIRE_MFA=true")
      end
      expect(report.checks.find { |check| check.name == "Clerk session token includes the MFA enrollment claim" }.status).to eq("PASS")
    end

    it "still fails when Clerk doesn't accept the configured key" do
      allow(http_get).to receive(:call).and_wrap_original do |original, uri, token|
        next [ 401, { "errors" => [] } ] if uri.host == "api.clerk.com"

        original.call(uri, token)
      end

      report = readiness.run(live: true)
      expect(report.failures.map(&:name)).to eq([ "Clerk Backend API accepts the configured key and matches MFA evidence" ])
      expect(report.failures.sole.detail).to eq("not verified")
    end

    it "makes every MFA check a hard FAIL again once REQUIRE_MFA=true, until it's evidenced" do
      env["REQUIRE_MFA"] = "true"
      report = readiness.run(live: true)

      expect(report.warnings.map(&:name).grep(/MFA/)).to be_empty
      expect(report.failures.map(&:name)).to include(*mfa_check_names, "Clerk session token includes the MFA enrollment claim")
      expect(report.failures.map(&:detail).uniq).to eq([ "not verified" ])
    end
  end

  it "requires instance-bound MFA evidence in addition to the attestation flag" do
    env.delete("CLERK_MFA_EVIDENCE_REF")

    report = readiness.run(live: false)

    expect(report.failures.map(&:name)).to include("MFA enforcement has instance-bound evidence")
  end

  it "rejects malformed or multiline MFA evidence bindings" do
    invalid_bindings = [
      [ "not-a-clerk-instance", "security-evidence/cornerstone" ],
      [ "ins_live", "security-evidence/cornerstone\nforged" ],
      [ "\nins_live", "security-evidence/cornerstone" ],
      [ "ins_live\r\n", "security-evidence/cornerstone" ],
      [ "ins_live", "\nsecurity-evidence/cornerstone" ],
      [ "ins_live", "security-evidence/cornerstone\r\n" ]
    ]

    invalid_bindings.each do |instance_id, evidence_ref|
      env["CLERK_MFA_ATTESTED_INSTANCE_ID"] = instance_id
      env["CLERK_MFA_EVIDENCE_REF"] = evidence_ref

      report = readiness.run(live: false)

      expect(report.failures.map(&:name)).to include("MFA enforcement has instance-bound evidence")
    end
  end

  it "requires the authenticated Clerk instance to match the MFA evidence" do
    allow(http_get).to receive(:call).and_wrap_original do |original, uri, token|
      next [ 200, { "id" => "ins_different" } ] if uri.host == "api.clerk.com"

      original.call(uri, token)
    end

    report = readiness.run(live: true)

    expect(report.failures.map(&:name)).to include(
      "Clerk Backend API accepts the configured key and matches MFA evidence"
    )
  end

  it "fails closed when the stored 2026 payroll tax constants drift" do
    allow(tax_configuration_valid).to receive(:call).and_return(false)

    report = readiness.run(live: false)

    expect(report.failures.map(&:name)).to include("official 2026 payroll tax and withholding configuration is loaded")
  end

  it "rejects broad and narrowly scoped public trusted-proxy ranges" do
    [ "0.0.0.0/0", "203.0.113.0/24" ].each do |network|
      config.action_dispatch.trusted_proxies = [ IPAddr.new(network) ]

      report = readiness.run(live: false)

      expect(report.failures.map(&:name)).to include("effective trusted proxies reject arbitrary public clients")
    end
  end

  it "still rejects Cloudflare's published ranges as trusted proxies" do
    config.action_dispatch.trusted_proxies = [ IPAddr.new("10.0.0.0/8"), *CloudflareIpRanges::NETWORKS ]

    report = readiness.run(live: false)

    expect(report.failures.map(&:name)).to include("effective trusted proxies reject arbitrary public clients")
  end

  it "accepts the vendored Cloudflare edge ranges" do
    expect(readiness.run(live: false).failures.map(&:name))
      .not_to include("vendored Cloudflare edge ranges are bounded public networks")
  end

  # Wider than published, inside a private block, or (the last three)
  # containing a private block while both endpoints are public.
  [ "0.0.0.0/0", "10.0.0.0/8", "::/0", "fc00::/32", "192.160.0.0/12", "169.240.0.0/12", "::/28" ].each do |network|
    it "rejects a vendored Cloudflare range of #{network}" do
      stub_const("CloudflareIpRanges::NETWORKS", [ *CloudflareIpRanges::NETWORKS, IPAddr.new(network) ])

      expect(readiness.run(live: false).failures.map(&:name))
        .to include("vendored Cloudflare edge ranges are bounded public networks")
    end
  end

  it "warns, without failing, when the Cloudflare ranges have not been reviewed in six months" do
    allow(CloudflareIpRanges).to receive(:stale?).and_return(true)

    report = readiness.run(live: false)
    check = report.checks.find { |item| item.name == "vendored Cloudflare edge ranges were reviewed recently" }

    expect(check).to have_attributes(passed: false, advisory: true)
    expect(report.failures.map(&:name)).not_to include(check.name)
  end

  it "rejects production origins with paths or non-standard ports" do
    [ "https://payroll.example.com/admin", "https://payroll.example.com:8443" ].each do |origin|
      env["CORS_ORIGINS"] = origin

      report = readiness.run(live: false)

      expect(report.failures.map(&:name)).to include("allowed frontend origins are explicit production HTTPS origins")
    end
  end

  it "requires the configured Resend sender domain to be verified for sending" do
    env["MAILER_FROM_EMAIL"] = "payroll@unverified.example"

    report = readiness.run(live: true)

    expect(report.failures.map(&:name)).to include("Resend API key and every application sender domain are ready")
  end

  it "requires every effective sender domain when direct Resend and mailer delivery differ" do
    env["RESEND_FROM_EMAIL"] = "direct@verified.example"
    env["MAILER_FROM_EMAIL"] = "invites@unverified.example"

    report = readiness.run(live: true)

    expect(report.failures.map(&:name)).to include("Resend API key and every application sender domain are ready")
  end

  it "accepts standards-compliant sender display names for verified domains" do
    env["RESEND_FROM_EMAIL"] = "Cornerstone Payroll <direct@example.com>"
    env["MAILER_FROM_EMAIL"] = "Cornerstone Invitations <invites@example.com>"

    report = with_sample_token { readiness.run(live: true) }

    expect(report).to be_passed
  end

  it "fails closed for an invalid application sender address" do
    env["MAILER_FROM_EMAIL"] = "not an email address"

    report = readiness.run(live: false)

    expect(report.failures.map(&:name)).to include("Resend credentials and sender are configured")
  end

  it "does not expose provider error messages in evidence" do
    secret_error = "provider rejected sk_live_do-not-print-this"
    allow(http_get).to receive(:call).and_raise(StandardError, secret_error)

    report = readiness.run(live: true)
    details = report.failures.map(&:detail).join(" ")

    expect(details).to include("StandardError while verifying")
    expect(details).not_to include(secret_error)
    expect(details).not_to include("sk_live_do-not-print-this")
  end

  it "cleans its exact R2 probe object when the read-back does not match" do
    allow(storage).to receive(:download).and_return("wrong payload")

    report = readiness.run(live: true)

    expect(report.failures.map(&:name)).to include("R2 upload/read/delete round trip succeeds")
    expect(storage.objects).to be_empty
    expect(storage.deleted.length).to eq(1)
  end

  it "attempts exact R2 cleanup even when the upload call raises" do
    allow(storage).to receive(:upload).and_raise(IOError, "simulated lost upload response")

    report = readiness.run(live: true)

    expect(report.failures.map(&:name)).to include("R2 upload/read/delete round trip succeeds")
    expect(storage.deleted.length).to eq(1)
  end

  describe "employee_web service checks" do
    let(:employee_env) do
      env.merge(
        "APP_PROCESS_ROLE" => "employee_web",
        "DB_POOL_MAX" => "3",
        "RACK_ATTACK_REDIS_URL" => "rediss://cache.example:6379"
      )
    end
    let(:employee_paths) do
      %w[/up(.:format) /health/dependencies(.:format) /api/v1/public/tenant_branding
         /api/v1/employee/context(.:format) /api/v1/auth/me(.:format)]
    end
    let(:probes) do
      {
        process_role: -> { "employee_web" },
        route_paths: -> { employee_paths },
        cable_mount_path: -> { nil },
        primary_pool_size: -> { 3 },
        rate_limit_store: -> { shared_store },
        rate_limit_probe: -> { true }
      }
    end

    let(:shared_store) { RackAttackStore::Failover.new(ActiveSupport::Cache::MemoryStore.new, RackAttackStore::MEMORY) }

    def employee_report(env_values = employee_env, live: false, **overrides)
      described_class.new(
        env: env_values, environment: environment, config: config, time_sources: -> { [] },
        job_adapter: FakeSolidQueueAdapter.new, cable_adapter: "solid_cable",
        tax_configuration_valid: -> { true }, tax_year_readiness: -> { { warnings: [] } },
        **probes, **overrides
      ).run(live: live)
    end

    def employee_failures(...)
      employee_report(...).failures.map(&:name).grep(/\Aemployee_web:/)
    end

    let(:rate_limit_probe_name) { "shared rate-limit store accepts a write and delete round trip" }
    let(:live_probes) do
      { primary_record: record_class, cache: cache, cache_record: record_class, queue_record: record_class,
        queue_process: queue_process, cable_record: record_class, storage_factory: -> { storage }, http_get: http_get,
        encrypted_data_probe: -> { true } }
    end

    it "adds four employee checks and passes with the planned settings" do
      report = employee_report

      expect(report).to be_passed
      expect(report.checks.length).to eq(29)
      expect(report.checks.map(&:name).grep(/\Aemployee_web:/).length).to eq(4)
    end

    it "skips the Tax document and Tax queue checks, which belong to Payroll web and the worker" do
      polled = class_double(SolidQueue::Process)
      allow(polled).to receive(:where).and_raise("the employee service never asks")
      names = employee_report(live: true, **live_probes, queue_process: polled,
        live_tax_practice_active: -> { raise "the employee service never asks" }).checks.map(&:name)

      expect(names).not_to include("a Solid Queue worker polls the tax_documents queue", "Tax document storage is configured",
        "Tax document malware scanner is configured")
      expect(names).to include("Sentry error tracking is configured")
    end

    it "does not apply to payroll_web or all processes" do
      %w[payroll_web all].each do |role|
        names = employee_report(employee_env.merge("APP_PROCESS_ROLE" => role)).checks.map(&:name)
        expect(names.grep(/\Aemployee_web:/)).to be_empty
      end
    end

    it "fails when payroll routes are mounted" do
      expect(employee_failures(employee_env, route_paths: -> { employee_paths + [ "/api/v1/admin/companies(.:format)" ] }))
        .to contain_exactly(/payroll routes or Cable/)
      expect(employee_failures(employee_env, route_paths: -> { employee_paths + [ "/cable" ] })).not_to be_empty
    end

    it "fails when Cable is mounted, the process booted with another role, or no routes exist" do
      expect(employee_failures(employee_env, cable_mount_path: -> { "/cable" })).not_to be_empty
      expect(employee_failures(employee_env, process_role: -> { "all" })).not_to be_empty
      expect(employee_failures(employee_env, route_paths: -> { [] })).not_to be_empty
    end

    it "requires DB_POOL_MAX of at most 3 that matches the effective primary pool" do
      expect(employee_failures(employee_env.except("DB_POOL_MAX"))).to contain_exactly(/database pool/)
      expect(employee_failures(employee_env.merge("DB_POOL_MAX" => "4"), primary_pool_size: -> { 4 })).to contain_exactly(/database pool/)
      expect(employee_failures(employee_env.merge("DB_POOL_MAX" => "0"), primary_pool_size: -> { 0 })).to contain_exactly(/database pool/)
      expect(employee_failures(employee_env.merge("DB_POOL_MAX" => "three"))).to contain_exactly(/database pool/)
      expect(employee_failures(employee_env, primary_pool_size: -> { 5 })).to contain_exactly(/database pool/)
      expect(employee_failures(employee_env.merge("DB_POOL_MAX" => "2"), primary_pool_size: -> { 2 })).to be_empty
    end

    it "requires a single Puma process and no Solid Queue supervisor inside Puma" do
      [ "2", "4" ].each do |workers|
        expect(employee_failures(employee_env.merge("WEB_CONCURRENCY" => workers))).to contain_exactly(/database pool/)
      end
      %w[true 1 on yes].each do |value|
        expect(employee_failures(employee_env.merge("SOLID_QUEUE_IN_PUMA" => value))).to contain_exactly(/database pool/)
      end
      [ {}, { "WEB_CONCURRENCY" => "1" }, { "WEB_CONCURRENCY" => "0" }, { "SOLID_QUEUE_IN_PUMA" => "false" } ].each do |settings|
        expect(employee_failures(employee_env.merge(settings))).to be_empty
      end
    end

    it "reads the primary pool size from the effective connection pool" do
      expect(ActiveRecord::Base.connection_pool.db_config.max_connections).to be_a(Integer)
    end

    it "requires a Redis URL and the effective shared Failover store" do
      expect(employee_failures(employee_env.except("RACK_ATTACK_REDIS_URL"))).to contain_exactly(/rate-limit counters/)
      expect(employee_failures(employee_env.merge("RACK_ATTACK_REDIS_URL" => "http://wrong-scheme.example")))
        .to contain_exactly(/rate-limit counters/)
      [ -> { RackAttackStore::MEMORY }, -> { Object.new }, -> { nil }, -> { ActiveSupport::Cache::MemoryStore.new } ].each do |store|
        expect(employee_failures(employee_env, rate_limit_store: store)).to contain_exactly(/rate-limit counters/)
      end
    end

    it "probes the shared store with a live round trip for employee_web" do
      expect(employee_report(live: true, **live_probes).checks.map(&:name)).to include(rate_limit_probe_name)
      failed = employee_report(live: true, **live_probes, rate_limit_probe: -> { false })
      expect(failed.failures.map(&:name)).to include(rate_limit_probe_name)
      raised = employee_report(live: true, **live_probes, rate_limit_probe: -> { raise "redis down sk_live_hidden" })
      expect(raised.failures.find { |check| check.name == rate_limit_probe_name }.detail).to eq("RuntimeError while verifying")
    end

    it "probes the shared store for any role once a shared URL is configured, and skips it otherwise" do
      payroll_env = employee_env.merge("APP_PROCESS_ROLE" => "payroll_web")
      expect(employee_report(payroll_env, live: true, **live_probes).checks.map(&:name)).to include(rate_limit_probe_name)
      expect(employee_report(payroll_env.except("RACK_ATTACK_REDIS_URL"), live: true, **live_probes).checks.map(&:name))
        .not_to include(rate_limit_probe_name)
    end

    it "round-trips the real Failover store through its shared side only" do
      shared = ActiveSupport::Cache::MemoryStore.new
      expect(RackAttackStore::Failover.new(shared, RackAttackStore::MEMORY).shared_round_trip).to be(true)
      expect(shared.instance_variable_get(:@data)).to be_empty

      down = instance_double(ActiveSupport::Cache::RedisCacheStore, write: nil, read: nil, delete: nil)
      expect(RackAttackStore::Failover.new(down, RackAttackStore::MEMORY).shared_round_trip).to be_falsey
      expect(down).to have_received(:delete)
    end

    it "requires CLERK_AUTHORIZED_PARTIES to be explicit production HTTPS origins" do
      expect(employee_failures(employee_env.merge("CLERK_AUTHORIZED_PARTIES" => " "))).to contain_exactly(/Clerk authorized parties/)
      expect(employee_failures(employee_env.except("CLERK_AUTHORIZED_PARTIES"))).to contain_exactly(/Clerk authorized parties/)
      [ "*", "http://payroll.example.com", "https://payroll.example.com,*", "https://payroll.example.com/path" ].each do |value|
        expect(employee_failures(employee_env.merge("CLERK_AUTHORIZED_PARTIES" => value))).to contain_exactly(/Clerk authorized parties/)
      end
    end

    it "reports probe errors as failures without leaking the error text" do
      report = employee_report(employee_env, route_paths: -> { raise "secret sk_live_hidden" })
      failure = report.failures.find { |check| check.name.start_with?("employee_web: process role") }

      expect(failure.detail).to eq("RuntimeError while verifying")
    end
  end

  # The rake task holds one TenantScope.as_system lease for the whole run.
  # Production has four database configs (primary, cache, queue, cable), so the
  # migration check also sees a second config here. Only two kinds of check may
  # fail: the RLS runtime role check, because the suite connects as the owner,
  # and the tax table checks, because the test schema has no verified tables.
  describe "the full production:readiness run under the raise-mode guard", :rls do
    let(:task) { Rake::Task["production:readiness"] }
    let(:shared_store) { RackAttackStore::Failover.new(ActiveSupport::Cache::MemoryStore.new, RackAttackStore::MEMORY) }
    let(:employee_env) do
      env.merge(
        "APP_PROCESS_ROLE" => "employee_web",
        "DB_POOL_MAX" => "3",
        "RACK_ATTACK_REDIS_URL" => "rediss://cache.example:6379",
        "TIME_TRACKING_ALLOWED_HOSTS" => "time.example.com",
        "RLS_CONTEXT_GUARD_MODE" => "raise",
        "RLS_DATABASE_URL" => "postgres://payroll_app@localhost/test"
      )
    end
    let(:secondary_config) do
      primary = ActiveRecord::Base.connection_db_config
      ActiveRecord::DatabaseConfigurations::HashConfig.new(
        primary.env_name, "readiness_secondary",
        primary.configuration_hash.merge(migrations_paths: primary.migrations_paths || "db/migrate")
      )
    end
    let(:full_readiness) do
      described_class.new(
        env: employee_env, environment: environment, config: config,
        cache: cache, queue_process: queue_process,
        job_adapter: FakeSolidQueueAdapter.new, cable_adapter: "solid_cable",
        storage_factory: -> { storage }, encryption_credentials: encryption_credentials,
        tax_configuration_valid: -> { true }, http_get: http_get,
        process_role: -> { "employee_web" },
        route_paths: -> { %w[/up(.:format) /api/v1/employee/context(.:format)] },
        cable_mount_path: -> { nil }, primary_pool_size: -> { 3 },
        rate_limit_store: -> { shared_store }, rate_limit_probe: -> { true }
      )
    end

    before do
      require "rake"
      Rails.application.load_tasks unless Rake::Task.task_defined?("production:readiness")
      task.reenable
      TenantScope.as_system(reason: "Create readiness fixture") do
        create(:time_tracking_source, base_url: "https://time.example.com")
      end
      allow(Resolv).to receive(:getaddresses).with("time.example.com").and_return([ "93.184.216.34" ])
      allow(DatabaseMigrationStatus).to receive(:current?).and_call_original
      configurations = ActiveRecord::Base.configurations
      allow(configurations).to receive(:configs_for).and_wrap_original do |original, **options|
        configs = original.call(**options)
        all_configs = options.key?(:env_name) && options[:name].nil? && !options[:include_hidden]
        all_configs ? [ *configs, secondary_config ] : configs
      end
    end

    it "runs every check through the task with no task-wide scope and without an unscoped query" do
      report = nil
      pool = ActiveRecord::Base.connection_pool

      with_sample_token do
        allow(described_class).to receive(:new).and_return(full_readiness)
        allow(full_readiness).to receive(:run).and_wrap_original do |original, **|
          expect(TenantScope.current).to be_nil
          report = original.call(live: true)
        end
        expect { task.invoke }.to raise_error(SystemExit).and output.to_stdout.and output.to_stderr
      end

      expect(report.checks.map(&:detail).grep(/TenantScope|RlsConnection/)).to be_empty
      expect(report.failures.map(&:name).grep_v(/\A\d{4} payroll tax tables are verified\z/))
        .to eq([ "RLS runtime role and kill switch privileges" ])
      expect(report.checks.find { |check| check.name == "time tracking destinations resolve only to public addresses" })
        .to have_attributes(passed: true)
      expect(ActiveRecord::Base.connection_pool).to equal(pool)
    end

    it "scopes each check itself when run outside the task" do
      report = with_sample_token { full_readiness.run(live: true) }

      expect(report.checks.map(&:detail).grep(/TenantScope|RlsConnection/)).to be_empty
      expect(report.failures.map(&:name).grep_v(/\A\d{4} payroll tax tables are verified\z/))
        .to eq([ "RLS runtime role and kill switch privileges" ])
    end
  end

  describe "Tax document storage, backup, and malware scanner checks" do
    let(:tax_check_names) do
      [
        "Tax document storage is configured",
        "Tax document backup storage is configured",
        "Tax document malware scanner is configured"
      ]
    end
    let(:tax_env) do
      {
        "TAX_DOCUMENTS_BUCKET" => "cornerstone-tax-documents-prod",
        "TAX_STORAGE_REGION" => "us-west-2",
        "TAX_STORAGE_ACCESS_KEY_ID" => "tax-storage-key",
        "TAX_STORAGE_SECRET_ACCESS_KEY" => "tax-storage-secret",
        "TAX_BACKUP_S3_BUCKET" => "cornerstone-tax-backups-prod",
        "TAX_BACKUP_S3_REGION" => "us-west-2",
        "TAX_BACKUP_S3_ACCESS_KEY_ID" => "tax-backup-key",
        "TAX_BACKUP_S3_SECRET_ACCESS_KEY" => "tax-backup-secret",
        "UPLOAD_SCANNER" => "guardduty",
        "UPLOAD_SCAN_BUCKET" => "cornerstone-tax-upload-scan-prod",
        "UPLOAD_SCAN_REGION" => "us-west-2",
        "UPLOAD_SCAN_ACCESS_KEY_ID" => "tax-scan-key",
        "UPLOAD_SCAN_SECRET_ACCESS_KEY" => "tax-scan-secret",
        "TAX_DATABASE_REGION" => "aws-us-west-2"
      }
    end

    def run_tax_readiness(custom_env: env, live_tax_active: false, live_tax_region_settings: [])
      described_class.new(
        env: custom_env,
        environment: environment,
        config: config,
        primary_record: record_class,
        cache: cache,
        cache_record: record_class,
        queue_record: record_class,
        queue_process: queue_process,
        cable_record: record_class,
        job_adapter: FakeSolidQueueAdapter.new,
        cable_adapter: "solid_cable",
        storage_factory: -> { storage },
        time_sources: -> { [] },
        encryption_credentials: encryption_credentials,
        encrypted_data_probe: encrypted_data_probe,
        tax_configuration_valid: tax_configuration_valid,
        tax_year_readiness: -> { { warnings: [] } },
        kiosk_lookup_key_versions: -> { [] },
        live_tax_practice_active: -> { live_tax_active },
        live_tax_region_settings: -> { live_tax_region_settings },
        http_get: http_get
      ).run(live: false)
    end

    it "reports Tax checks as non-blocking advisory warnings when completely unset and no live Tax org is active" do
      report = run_tax_readiness(custom_env: env, live_tax_active: false)
      expect(report.passed?).to be(true)
      expect(report.warnings.map(&:name)).to include(*tax_check_names)
      expect(report.failures.map(&:name)).not_to include(*tax_check_names)
    end

    it "fails closed when a live organization has Tax Practice active and Tax env vars are unset" do
      report = run_tax_readiness(custom_env: env, live_tax_active: true)
      expect(report.passed?).to be(false)
      expect(report.failures.map(&:name)).to include(*tax_check_names)
    end

    it "fails closed when Tax storage, backup, or scanner env vars are partially or invalidly configured" do
      partial = env.merge("TAX_DOCUMENTS_BUCKET" => "tax-vault-only", "UPLOAD_SCANNER" => "guardduty")
      report = run_tax_readiness(custom_env: partial, live_tax_active: false)
      expect(report.passed?).to be(false)
      expect(report.failures.map(&:name)).to include(
        "Tax document storage is configured",
        "Tax document malware scanner is configured"
      )
      expect(report.warnings.map(&:name)).to include("Tax document backup storage is configured")
    end

    it "passes all three Tax checks when dedicated storage, backup, and GuardDuty scanner env vars are configured" do
      report = run_tax_readiness(custom_env: env.merge(tax_env), live_tax_active: true)
      expect(report.passed?).to be(true)
      tax_checks = report.checks.select { |check| tax_check_names.include?(check.name) }
      expect(tax_checks).to all(have_attributes(passed: true))
      expect(tax_checks.find { |check| check.name == "Tax document malware scanner is configured" }.detail)
        .to eq("configured (guardduty)")
    end

    it "skips Tax document configuration checks on employee_web processes" do
      report = run_tax_readiness(custom_env: env.merge("APP_PROCESS_ROLE" => ProcessRole::EMPLOYEE_WEB), live_tax_active: true)
      expect(report.checks.map(&:name)).not_to include(*tax_check_names)
    end

    it "treats non-US Tax regions as an advisory warning while no live Tax org is active, and fails closed when a live us_only org is active" do
      apac_env = tax_env.merge(
        "TAX_STORAGE_REGION" => "ap-southeast-1",
        "TAX_BACKUP_S3_REGION" => "ap-southeast-1",
        "UPLOAD_SCAN_REGION" => "ap-southeast-1"
      )

      advisory_report = run_tax_readiness(custom_env: env.merge(apac_env), live_tax_active: false)
      expect(advisory_report.passed?).to be(true)
      expect(advisory_report.warnings.map(&:name)).to include("Tax hosting regions match compliance policy")

      blocking_report = run_tax_readiness(custom_env: env.merge(apac_env), live_tax_active: true)
      expect(blocking_report.passed?).to be(false)
      expect(blocking_report.failures.map(&:name)).to include("Tax hosting regions match compliance policy")

      without_db_report = run_tax_readiness(custom_env: env.merge(tax_env.except("TAX_DATABASE_REGION")), live_tax_active: true)
      expect(without_db_report.passed?).to be(false)
      expect(without_db_report.failures.map(&:name)).to include("Tax hosting regions match compliance policy")

      interim_setting = TaxPracticeSetting.new(hosting_region_policy: "us_preferred_interim_apac")
      interim_report = run_tax_readiness(
        custom_env: env.merge(apac_env),
        live_tax_active: true,
        live_tax_region_settings: [ interim_setting ]
      )
      expect(interim_report.passed?).to be(true)
    end
  end
end
