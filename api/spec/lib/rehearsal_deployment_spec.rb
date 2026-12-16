# frozen_string_literal: true

require "rails_helper"

# p4.07 (#999): DEPLOYMENT_ENV=rehearsal boots the production build for the
# isolated Oregon Tax migration rehearsal with nothing but S3 for the
# rehearsal and legacy buckets reachable.
RSpec::Matchers.define_negated_matcher :exclude, :include

RSpec.describe RehearsalDeployment do
  let(:production) { ActiveSupport::EnvironmentInquirer.new("production") }
  let(:rehearsal_env) do
    {
      "DEPLOYMENT_ENV" => "rehearsal", "RAILS_ENV" => "production", "TAX_REHEARSAL_MODE" => "isolated_oregon",
      "PORTAL_EMAIL_NOTIFICATIONS_ENABLED" => "false", "TAX_DATABASE_REGION" => "aws-us-west-2", "TAX_STORAGE_REGION" => "us-west-2",
      "TAX_DOCUMENTS_BUCKET" => "tax-documents-rehearsal-usw2", "TAX_STORAGE_ACCESS_KEY_ID" => "synthetic-rehearsal-key-id",
      "TAX_STORAGE_SECRET_ACCESS_KEY" => "synthetic-rehearsal-secret", "LEGACY_TAX_S3_BUCKET" => "legacy-tax-documents-snapshot",
      "LEGACY_TAX_S3_REGION" => "ap-southeast-2", "ACTIVE_STORAGE_SERVICE" => "local", "R2_STORAGE_BACKEND" => "local",
      "DATABASE_URL" => "postgresql://payroll@ep-rehearsal-000003.us-west-2.aws.neon.tech/payroll_rehearsal",
      "PRODUCTION_DATABASE_HOSTS" => "ep-production-000004.us-west-2.aws.neon.tech"
    }
  end
  let(:target_host) { "tax-documents-rehearsal-usw2.s3.us-west-2.amazonaws.com" }
  let(:legacy_host) { "legacy-tax-documents-snapshot.s3.ap-southeast-2.amazonaws.com" }

  describe ".validate!" do
    it "does nothing outside rehearsal mode" do
      expect(described_class.validate!(env: { "DEPLOYMENT_ENV" => "production", "RESEND_API_KEY" => "re_live" })).to be(true)
      expect(described_class.validate!(env: {})).to be(true)
    end

    it "accepts an isolated Oregon rehearsal and passes the production boot checks" do
      expect(described_class.validate!(env: rehearsal_env)).to be(true)
      expect(StagingOutboundPolicy.validate_deployment!(env: rehearsal_env, environment: production)).to be(true)
      expect(StagingOutboundPolicy.validate!(env: rehearsal_env)).to be(true)
      expect(StagingOutboundPolicy.staging?(rehearsal_env)).to be(false)
    end

    it "refuses the rehearsal settings that aren't isolated Oregon ones" do
      {
        "TAX_REHEARSAL_MODE" => [ "production", /TAX_REHEARSAL_MODE must be isolated_oregon/ ],
        "PORTAL_EMAIL_NOTIFICATIONS_ENABLED" => [ "true", /PORTAL_EMAIL_NOTIFICATIONS_ENABLED off/ ],
        "TAX_DATABASE_REGION" => [ "aws-ap-southeast-1", /TAX_DATABASE_REGION must be aws-us-west-2/ ],
        "TAX_STORAGE_REGION" => [ "ap-southeast-2", /TAX_STORAGE_REGION must be us-west-2/ ],
        "TAX_DOCUMENTS_BUCKET" => [ "cornerstone-tax-documents-prod-usw2", /TAX_DOCUMENTS_BUCKET must name a rehearsal bucket/ ],
        "TAX_QUARANTINE_BUCKET" => [ "legacy-tax-documents-snapshot", /TAX_QUARANTINE_BUCKET must not be the legacy bucket/ ],
        "TAX_STORAGE_BACKEND" => [ "local", /Remove TAX_STORAGE_BACKEND/ ]
      }.each do |name, (value, message)|
        expect { described_class.validate!(env: rehearsal_env.merge(name => value)) }
          .to raise_error(described_class::ConfigurationError, message) { |error| expect(error.message).not_to include(value) }
      end
    end

    it "refuses every setting that would reach another service, without printing its value" do
      %w[RESEND_API_KEY SENTRY_DSN R2_ACCESS_KEY_ID BACKUP_S3_BUCKET TAX_BACKUP_S3_BUCKET UPLOAD_SCAN_BUCKET AWS_ACCESS_KEY_ID
         TAX_STORAGE_ENDPOINT OPENROUTER_API_KEY CST_API_TOKEN WORKOS_API_KEY RACK_ATTACK_REDIS_URL].each do |name|
        expect { described_class.validate!(env: rehearsal_env.merge(name => "synthetic-value-0001")) }
          .to raise_error(described_class::ConfigurationError) { |error| expect(error.message).to include(name).and(exclude("synthetic-value-0001")) }
      end
      expect { described_class.validate!(env: rehearsal_env.merge("CLERK_SECRET_KEY" => "sk_live_synthetic")) }
        .to raise_error(described_class::ConfigurationError, /live keys \(CLERK_SECRET_KEY\)/)
      expect { described_class.validate!(env: rehearsal_env.merge("ACTIVE_STORAGE_SERVICE" => "S3")) }
        .to raise_error(described_class::ConfigurationError, /ACTIVE_STORAGE_SERVICE=local/)
      expect { described_class.validate!(env: rehearsal_env.merge("UPLOAD_SCANNER" => "guardduty")) }
        .to raise_error(described_class::ConfigurationError, /UPLOAD_SCANNER/)
    end

    it "refuses a production or shared bucket as the legacy bucket, and keeps the legacy accounting bucket allowed" do
      described_class::PRODUCTION_BUCKETS.each do |bucket|
        expect { described_class.validate!(env: rehearsal_env.merge("LEGACY_TAX_S3_BUCKET" => bucket.upcase)) }
          .to raise_error(described_class::ConfigurationError, "LEGACY_TAX_S3_BUCKET must not be a production or shared bucket")
      end
      described_class::SHARED_BUCKET_ENV.each do |name|
        shared = rehearsal_env.merge(name => "payroll-shared-files", "LEGACY_TAX_S3_BUCKET" => "payroll-shared-files")
        expect(described_class.storage_failure(shared)).to eq("LEGACY_TAX_S3_BUCKET must not be a production or shared bucket")
      end
      expect(described_class.validate!(env: rehearsal_env.merge("LEGACY_TAX_S3_BUCKET" => "cornerstone-accounting-documents"))).to be(true)
    end

    it "refuses a legacy snapshot on a production database host, pooled or direct, in URL or keyword form" do
      [ "postgresql://reader@ep-production-000004.us-west-2.aws.neon.tech/tax",
        "postgresql://reader@ep-production-000004-pooler.us-west-2.aws.neon.tech/tax",
        "postgresql://reader@EP-PRODUCTION-000004.US-WEST-2.AWS.NEON.TECH:5432/tax?sslmode=require",
        "host=ep-production-000004-pooler.us-west-2.aws.neon.tech dbname=tax" ].each do |url|
        expect { described_class.validate!(env: rehearsal_env.merge("LEGACY_TAX_DATABASE_URL" => url)) }
          .to raise_error(described_class::ConfigurationError, "LEGACY_TAX_DATABASE_URL must not be on PRODUCTION_DATABASE_HOSTS")
      end
      snapshot = rehearsal_env.merge("LEGACY_TAX_DATABASE_URL" => "postgresql://reader@ep-snapshot-000005.us-west-2.aws.neon.tech/tax")
      expect(described_class.validate!(env: snapshot)).to be(true)
    end

    it "refuses a production database host, pooled or direct, and database routing overrides" do
      %w[DATABASE_URL RLS_DATABASE_URL MIGRATION_DATABASE_URL].each do |name|
        [ "ep-production-000004", "ep-production-000004-pooler" ].each do |endpoint|
          url = "postgresql://payroll@#{endpoint}.us-west-2.aws.neon.tech/payroll"
          expect { described_class.validate!(env: rehearsal_env.merge(name => url)) }
            .to raise_error(described_class::ConfigurationError, /#{name} must not be on PRODUCTION_DATABASE_HOSTS/)
        end
      end
      expect { described_class.validate!(env: rehearsal_env.except("PRODUCTION_DATABASE_HOSTS")) }
        .to raise_error(described_class::ConfigurationError, /requires PRODUCTION_DATABASE_HOSTS/)
      expect { described_class.validate!(env: rehearsal_env.merge("PGHOST" => "ep-production-000004.us-west-2.aws.neon.tech")) }
        .to raise_error(described_class::ConfigurationError, /Remove PGHOST/)
    end
  end

  describe "outbound containment" do
    it "allows only HTTPS S3 for the rehearsal buckets and the legacy bucket" do
      expect(described_class.outbound_allowed?(target_host, 443, true, env: rehearsal_env)).to be(true)
      expect(described_class.outbound_allowed?(legacy_host, 443, true, env: rehearsal_env)).to be(true)
      expect(described_class.outbound_allowed?("s3.us-west-2.amazonaws.com", 443, true, env: rehearsal_env)).to be(true)
      expect(described_class.outbound_allowed?(target_host, 80, false, env: rehearsal_env)).to be(false)
      [ "api.resend.com", "api.clerk.com", "hooks.example.test", "o0.ingest.sentry.io", "169.254.169.254",
        "cornerstone-tax-documents-prod-usw2.s3.us-west-2.amazonaws.com", "legacy-tax-documents-snapshot.s3.us-west-2.amazonaws.com",
        "tax-documents-rehearsal-usw2.s3.ap-southeast-2.amazonaws.com" ].each do |host|
        expect(described_class.outbound_allowed?(host, 443, true, env: rehearsal_env)).to be(false), host
      end
    end

    it "writes only to the rehearsal buckets and only reads the legacy bucket" do
      expect(described_class.request_allowed?(target_host, "/tax_quarantine/org/1/x", "PUT", env: rehearsal_env)).to be(true)
      expect(described_class.request_allowed?(target_host, "/tax_quarantine/org/1/x", "DELETE", env: rehearsal_env)).to be(true)
      expect(described_class.request_allowed?(legacy_host, "/documents/1.pdf", "GET", env: rehearsal_env)).to be(true)
      expect(described_class.request_allowed?(legacy_host, "/documents/1.pdf", "HEAD", env: rehearsal_env)).to be(true)
      %w[PUT POST DELETE].each do |method|
        expect(described_class.request_allowed?(legacy_host, "/documents/1.pdf", method, env: rehearsal_env)).to be(false)
      end
      # Path-style: the bucket in the path decides.
      path_style = "s3.us-west-2.amazonaws.com"
      expect(described_class.request_allowed?(path_style, "/tax-documents-rehearsal-usw2/x", "PUT", env: rehearsal_env)).to be(true)
      expect(described_class.request_allowed?(path_style, "/cornerstone-tax-documents-prod-usw2/x", "GET", env: rehearsal_env)).to be(false)
      sydney = rehearsal_env.merge("LEGACY_TAX_S3_REGION" => "us-west-2")
      expect(described_class.request_allowed?(path_style, "/legacy-tax-documents-snapshot/x", "GET", env: sydney)).to be(true)
      expect(described_class.request_allowed?(path_style, "/legacy-tax-documents-snapshot/x", "PUT", env: sydney)).to be(false)
    end

    it "refuses every other host at the HTTP guard and sends no mail" do
      stub_const("ENV", ENV.to_h.merge(rehearsal_env))
      [ "api.resend.com", "hooks.example.test" ].each do |host|
        expect { StagingOutboundPolicy.http_host!(host, 443, true) }
          .to raise_error(StagingOutboundPolicy::Blocked, "Outbound network disabled by rehearsal deployment policy")
      end
      http = Net::HTTP.new(legacy_host, 443).tap { |client| client.use_ssl = true }
      expect { StagingOutboundPolicy.http_request!(http, Net::HTTP::Put.new("/documents/1.pdf")) }
        .to raise_error(StagingOutboundPolicy::Blocked, "Request blocked by rehearsal deployment policy")
      expect(StagingOutboundPolicy.http_request!(http, Net::HTTP::Get.new("/documents/1.pdf"))).to be(true)

      expect(StagingMailTransport.available?).to be(false)
      expect(Resend::Emails).not_to receive(:send)
      expect(StagingMailTransport.deliver(to: "client@example.test", subject: "Invite", text: "Hello")).to include("suppressed" => true)
      message = Mail.new(to: "client@example.test", subject: "Invite", body: "Hello")
      message.delivery_method(:smtp)
      StagingMailInterceptor.delivering_email(message)
      expect(message.perform_deliveries).to be(false)
      # The forced path ignores perform_deliveries; the adapter still suppresses.
      expect(message.delivery_method).to be_a(StagingActionMailerDelivery)
      results = []
      allow(StagingMailTransport).to receive(:deliver).and_wrap_original { |method, *args| method.call(*args).tap { |result| results << result } }
      message.deliver!
      expect(results).to eq([ { "id" => nil, "suppressed" => true } ])
    end
  end

  describe "Tax document storage" do
    it "stores in an Oregon rehearsal bucket and refuses a production or shared one" do
      expect(TaxDocumentStorage.configuration_failure(env: rehearsal_env, environment: production)).to be_nil
      {
        "TAX_DOCUMENTS_BUCKET" => "cornerstone-tax-documents-prod-usw2", "TAX_QUARANTINE_BUCKET" => "cornerstone-tax-upload-scan-prod-usw2",
        "TAX_STORAGE_REGION" => "ap-southeast-2", "TAX_REHEARSAL_MODE" => "staging"
      }.each do |name, value|
        failure = TaxDocumentStorage.configuration_failure(env: rehearsal_env.merge(name => value), environment: production)
        expect(failure).to start_with("Rehearsal Tax document storage refused: ").and(include(name)).and(exclude(value))
      end
      shared = rehearsal_env.merge("TAX_QUARANTINE_BUCKET" => "payroll-rehearsal-files", "R2_BUCKET_NAME" => "payroll-rehearsal-files")
      expect(TaxDocumentStorage.configuration_failure(env: shared, environment: production))
        .to include("TAX_QUARANTINE_BUCKET must not be a production or shared bucket")
    end

    it "leaves staging and production storage rules as they were" do
      staging = { "DEPLOYMENT_ENV" => "staging", "TAX_STORAGE_BACKEND" => "local" }
      expect(TaxDocumentStorage.local?(staging, environment: production)).to be(true)
      expect(TaxDocumentStorage.configuration_failure(env: staging.except("TAX_STORAGE_BACKEND"), environment: production))
        .to eq("Staging keeps Tax documents on local disk (TAX_STORAGE_BACKEND=local)")
      live = rehearsal_env.merge("DEPLOYMENT_ENV" => "production", "TAX_DOCUMENTS_BUCKET" => "cornerstone-tax-documents-prod-usw2")
      expect(TaxDocumentStorage.configuration_failure(env: live, environment: production)).to be_nil
    end
  end

  # A Rails database configuration with database_tasks: false, which
  # configs_for leaves out unless asked for hidden ones, on a production host.
  def hidden_production_config!
    primary = ActiveRecord::Base.connection_db_config.configuration_hash.stringify_keys
    configurations = ActiveRecord::DatabaseConfigurations.new(Rails.env => {
      "primary" => primary,
      "audit" => { "adapter" => "postgresql", "host" => "ep-production-000004.us-west-2.aws.neon.tech.", "database" => "audit",
                   "database_tasks" => false }
    })
    expect(configurations.configs_for(env_name: Rails.env).map(&:name)).to eq([ "primary" ])
    allow(ActiveRecord::Base).to receive(:configurations).and_return(configurations)
  end

  describe "hardened production database checks at boot" do
    it "refuses a trailing-dot production host, hostaddr, and a hidden Rails configuration on a production host" do
      expect(described_class.validate!(env: rehearsal_env)).to be(true)
      production = "ep-production-000004.us-west-2.aws.neon.tech"
      expect { described_class.validate!(env: rehearsal_env.merge("DATABASE_URL" => "postgresql://payroll@#{production}./payroll")) }
        .to raise_error(described_class::ConfigurationError, "DATABASE_URL must not be on PRODUCTION_DATABASE_HOSTS")
      expect do
        described_class.validate!(env: rehearsal_env.merge("PRODUCTION_DATABASE_HOSTS" => "ep-rehearsal-000003.us-west-2.aws.neon.tech."))
      end.to raise_error(described_class::ConfigurationError, "DATABASE_URL must not be on PRODUCTION_DATABASE_HOSTS")
      expect do
        described_class.validate!(env: rehearsal_env.merge(
          "MIGRATION_DATABASE_URL" => "postgresql://owner@ep-rehearsal-000003.us-west-2.aws.neon.tech/payroll?hostaddr=10.0.0.4"
        ))
      end.to raise_error(described_class::ConfigurationError, "MIGRATION_DATABASE_URL must not set hostaddr")
      expect do
        described_class.validate!(env: rehearsal_env.merge(
          "LEGACY_TAX_DATABASE_URL" => "host=ep-snapshot-000005.us-west-2.aws.neon.tech hostaddr=#{production} dbname=tax"
        ))
      end.to raise_error(described_class::ConfigurationError, "LEGACY_TAX_DATABASE_URL must not be on PRODUCTION_DATABASE_HOSTS")
      expect do
        described_class.validate!(env: rehearsal_env.merge(
          "LEGACY_TAX_DATABASE_URL" => "host=ep-snapshot-000005.us-west-2.aws.neon.tech hostaddr=10.0.0.5 dbname=tax"
        ))
      end.to raise_error(described_class::ConfigurationError, "LEGACY_TAX_DATABASE_URL must not set hostaddr")

      hidden_production_config!
      expect { described_class.validate!(env: rehearsal_env) }
        .to raise_error(described_class::ConfigurationError, "A Rails database configuration must not be on PRODUCTION_DATABASE_HOSTS")
    end
  end

  describe ".rehearsal_time_history_allowed?" do
    let(:rehearsal_database) { { host: "ep-rehearsal-000003-pooler.us-west-2.aws.neon.tech", database: "payroll_rehearsal" } }

    def allowed?(env = rehearsal_env, database_config: rehearsal_database)
      described_class.rehearsal_time_history_allowed?(env: env, database_config: database_config)
    end

    it "allows only the isolated Oregon rehearsal with PRODUCTION_DATABASE_HOSTS set and no Payroll database on it" do
      expect(allowed?).to be(true)

      [ nil, "production", "staging", "local", "Rehearsal" ].each do |deployment|
        expect(allowed?(rehearsal_env.merge("DEPLOYMENT_ENV" => deployment).compact)).to be(false), deployment.inspect
      end
      [ nil, "", "isolated", "ISOLATED_OREGON" ].each do |mode|
        expect(allowed?(rehearsal_env.merge("TAX_REHEARSAL_MODE" => mode).compact)).to be(false), mode.inspect
      end
      [ nil, "", " , " ].each do |hosts|
        expect(allowed?(rehearsal_env.merge("PRODUCTION_DATABASE_HOSTS" => hosts).compact)).to be(false), hosts.inspect
      end
      expect(allowed?(rehearsal_env.except("DATABASE_URL"))).to be(false)
    end

    it "refuses when any Payroll database setting or the connected configuration is a production host, pooled or direct" do
      production = "ep-production-000004.us-west-2.aws.neon.tech"
      %w[DATABASE_URL RLS_DATABASE_URL MIGRATION_DATABASE_URL].each do |name|
        [ "postgresql://payroll@#{production}/payroll", "postgresql://payroll@ep-production-000004-pooler.us-west-2.aws.neon.tech/payroll",
          "host=#{production.upcase} dbname=payroll" ].each do |url|
          expect(allowed?(rehearsal_env.merge(name => url))).to be(false), "#{name} #{url}"
        end
      end
      expect(allowed?(database_config: { host: "ep-production-000004-pooler.us-west-2.aws.neon.tech" })).to be(false)
      expect(allowed?(database_config: { url: "postgresql://payroll@#{production}/payroll" })).to be(false)
    end

    it "refuses a padded rehearsal mode at boot and at runtime" do
      [ " isolated_oregon", "isolated_oregon ", "isolated_oregon\n" ].each do |mode|
        expect(allowed?(rehearsal_env.merge("TAX_REHEARSAL_MODE" => mode))).to be(false), mode.inspect
        expect(described_class.setting_failure(rehearsal_env.merge("TAX_REHEARSAL_MODE" => mode))).to eq("TAX_REHEARSAL_MODE must be isolated_oregon")
        expect(described_class.storage_failure(rehearsal_env.merge("TAX_REHEARSAL_MODE" => mode))).to eq("TAX_REHEARSAL_MODE must be isolated_oregon")
      end
    end

    it "matches production hosts without their trailing DNS dot, on either side" do
      expect(allowed?(rehearsal_env.merge("DATABASE_URL" => "postgresql://payroll@ep-production-000004.us-west-2.aws.neon.tech./payroll")))
        .to be(false)
      expect(allowed?(rehearsal_env.merge("PRODUCTION_DATABASE_HOSTS" => "ep-rehearsal-000003.us-west-2.aws.neon.tech.."))).to be(false)
      expect(allowed?(database_config: { host: "ep-production-000004-pooler.us-west-2.aws.neon.tech." })).to be(false)
    end

    it "checks hostaddr alongside host and refuses either override" do
      production = "ep-production-000004.us-west-2.aws.neon.tech"
      expect(allowed?(rehearsal_env.merge(
        "RLS_DATABASE_URL" => "postgresql://app@ep-rehearsal-000003.us-west-2.aws.neon.tech/payroll?hostaddr=#{production}"
      ))).to be(false)
      expect(allowed?(rehearsal_env.merge(
        "DATABASE_URL" => "host=ep-rehearsal-000003.us-west-2.aws.neon.tech hostaddr=10.0.0.4 dbname=payroll"
      ))).to be(false)
      expect(allowed?(database_config: { host: "ep-rehearsal-000003.us-west-2.aws.neon.tech", hostaddr: "10.0.0.4" })).to be(false)
      expect(allowed?(rehearsal_env.merge("PGHOSTADDR" => "10.0.0.4"))).to be(false)
      expect(allowed?(rehearsal_env.merge(
        "LEGACY_TAX_DATABASE_URL" => "postgresql://ro@#{production}/tax"
      ))).to be(false)
      expect(allowed?(rehearsal_env.merge(
        "LEGACY_TAX_DATABASE_URL" => "postgresql://ro@ep-rehearsal-000003.us-west-2.aws.neon.tech/tax?hostaddr=10.0.0.4"
      ))).to be(false)
    end

    it "reads every Rails configuration, hidden ones included" do
      hidden_production_config!
      expect(allowed?).to be(false)
      expect(described_class.rehearsal_time_history_allowed?(env: rehearsal_env)).to be(false)
    end

    it "reads the connected configuration when none is given, and answers false for anything it can't read" do
      connected = "ep-prod-connected.us-west-2.aws.neon.tech"
      allow(described_class).to receive(:connected_database_config).and_return(host: connected, database: "payroll")
      expect(described_class.rehearsal_time_history_allowed?(env: rehearsal_env)).to be(true)
      expect(described_class.rehearsal_time_history_allowed?(env: rehearsal_env.merge(
        "PRODUCTION_DATABASE_HOSTS" => "ep-production-000004.us-west-2.aws.neon.tech,#{connected}."
      ))).to be(false)
      expect(allowed?(rehearsal_env.merge("RLS_DATABASE_URL" => "postgresql://[broken"))).to be(false)
    end
  end
end
