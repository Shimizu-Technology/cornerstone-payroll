# frozen_string_literal: true

require "rails_helper"
require "open3"
require "json"

# p4.07 (#999): the production build boots under DEPLOYMENT_ENV=rehearsal
# with only the rehearsal's own settings (no .env, nothing inherited), keeps
# every outbound path closed (mail too, even forced), stores Tax documents
# only in an Oregon rehearsal bucket, and logs to stderr from boot on, so
# stdout carries only what the command prints. A production bucket fails boot.
RSpec::Matchers.define_negated_matcher :exclude, :include

RSpec.describe "DEPLOYMENT_ENV=rehearsal production boot" do
  let(:rehearsal_env) do
    {
      "RAILS_ENV" => "production", "DEPLOYMENT_ENV" => "rehearsal", "SECRET_KEY_BASE" => SecureRandom.hex(64),
      "ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY" => SecureRandom.hex(16),
      "ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY" => SecureRandom.hex(16),
      "ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT" => SecureRandom.hex(16),
      "DATABASE_URL" => "postgresql://payroll@127.0.0.1:1/payroll_rehearsal", "PRODUCTION_DATABASE_HOSTS" => "production-db.invalid",
      "ACTIVE_STORAGE_SERVICE" => "local", "R2_STORAGE_BACKEND" => "local",
      "TAX_REHEARSAL_MODE" => "isolated_oregon", "PORTAL_EMAIL_NOTIFICATIONS_ENABLED" => "false",
      "TAX_DATABASE_REGION" => "aws-us-west-2", "TAX_STORAGE_REGION" => "us-west-2",
      "TAX_DOCUMENTS_BUCKET" => "tax-documents-rehearsal-usw2", "TAX_STORAGE_ACCESS_KEY_ID" => "synthetic-rehearsal-key-id",
      "TAX_STORAGE_SECRET_ACCESS_KEY" => "synthetic-rehearsal-secret", "LEGACY_TAX_S3_BUCKET" => "legacy-tax-documents-snapshot",
      "LEGACY_TAX_S3_REGION" => "ap-southeast-2"
    }
  end

  def boot(env, code)
    rails(env, "runner", code)
  end

  def rails(env, *args)
    # Only what Ruby and Bundler need to run, so no .env, credential or
    # database setting of this process leaks into the rehearsal boot.
    inherited = ENV.to_h.select { |name, _| name.match?(/\A(?:PATH|HOME|LANG|LC_\w+|TMPDIR|BUNDLE_\w+|GEM_\w+|RBENV_\w+|RUBY\w*|BOOTSNAP_\w+)\z/) }
    Open3.capture3(inherited.merge(env), "bundle", "exec", "rails", *args, chdir: File.expand_path("../..", __dir__), unsetenv_others: true)
  end

  it "boots with outbound mail and network closed and Oregon rehearsal storage open" do
    code = <<~RUBY_CODE
      blocked = lambda do |url|
        Net::HTTP.get_response(URI(url))
        "allowed"
      rescue StagingOutboundPolicy::Blocked
        "blocked"
      end
      prod = ENV.to_h.merge("TAX_DOCUMENTS_BUCKET" => "cornerstone-tax-documents-prod-usw2")
      puts JSON.generate(
        rails_env: Rails.env, staging: StagingOutboundPolicy.staging?, rehearsal: RehearsalDeployment.rehearsal?,
        storage_failure: TaxDocumentStorage.configuration_failure, storage_local: TaxDocumentStorage.local?,
        production_bucket: TaxDocumentStorage.configuration_failure(env: prod),
        mail_available: StagingMailTransport.available?,
        mail: StagingMailTransport.deliver(to: "client@example.test", subject: "Invite", text: "Hello"),
        resend: blocked.call("https://api.resend.com/emails"), webhook: blocked.call("https://hooks.example.test/notify"),
        production_bucket_host: blocked.call("https://cornerstone-tax-documents-prod-usw2.s3.us-west-2.amazonaws.com/x"),
        legacy_write: RehearsalDeployment.request_allowed?("legacy-tax-documents-snapshot.s3.ap-southeast-2.amazonaws.com", "/x", "PUT"),
        rehearsal_write: RehearsalDeployment.request_allowed?("tax-documents-rehearsal-usw2.s3.us-west-2.amazonaws.com", "/x", "PUT")
      )
    RUBY_CODE
    output, error, status = boot(rehearsal_env, code)

    expect(status.success?).to eq(true), error
    # All of stdout is the one JSON line: startup logs went to stderr.
    result = JSON.parse(output)
    expect(error).to include("CONNECTED_PAYROLL_MODE=", "[WriteMaintenance] enabled=")
    expect(result).to eq(
      "rails_env" => "production", "staging" => false, "rehearsal" => true, "storage_failure" => nil, "storage_local" => false,
      "production_bucket" => "Rehearsal Tax document storage refused: TAX_DOCUMENTS_BUCKET must name a rehearsal bucket",
      "mail_available" => false, "mail" => { "id" => nil, "suppressed" => true },
      "resend" => "blocked", "webhook" => "blocked", "production_bucket_host" => "blocked",
      "legacy_write" => false, "rehearsal_write" => true
    )
  end

  it "suppresses mail delivered by force through Action Mailer and Mail, reaching no adapter or transport" do
    code = <<~RUBY_CODE
      recorded = []
      recorder = Class.new do
        define_method(:initialize) { |*| nil }
        define_method(:deliver!) { |message| recorded << message.subject }
      end
      resend = 0
      Resend::Emails.define_singleton_method(:send) { |*| resend += 1 }
      transport = []
      StagingMailTransport.singleton_class.prepend(Module.new do
        define_method(:deliver) { |*args, **options| super(*args, **options).tap { |result| transport << result } }
      end)
      mailer = Class.new(ActionMailer::Base) do
        def self.name = "RehearsalProbeMailer"
        def probe = mail(from: "payroll@example.test", to: "client@example.test", subject: "Invite", body: "Hello")
      end
      delivery = mailer.probe
      delivery.message.delivery_method(recorder)
      delivery.deliver_now!
      mail = Mail.new(from: "payroll@example.test", to: "client@example.test", subject: "Direct", body: "Hello")
      mail.delivery_method(:smtp, address: "127.0.0.1", port: 1)
      mail.deliver!
      puts JSON.generate(recorded: recorded, resend: resend, transport: transport,
        action_mailer_adapter: delivery.message.delivery_method.class.name, mail_adapter: mail.delivery_method.class.name)
    RUBY_CODE
    output, error, status = boot(rehearsal_env, code)

    expect(status.success?).to eq(true), error
    # Both forced deliveries reached only the staging adapter, whose
    # transport suppressed them: no recorder, SMTP or Resend delivery.
    expect(JSON.parse(output)).to eq("recorded" => [], "resend" => 0,
      "transport" => [ { "id" => nil, "suppressed" => true } ] * 2,
      "action_mailer_adapter" => "StagingActionMailerDelivery", "mail_adapter" => "StagingActionMailerDelivery")
  end

  it "prints nothing on stdout when the rehearsal task refuses" do
    output, error, status = rails(rehearsal_env, "operations:tax_migration:rehearse")

    expect(status.success?).to be(false)
    expect(output).to eq("")
    expect(error).to include("Tax migration rehearsal refused (TaxMigration::Refused): LEGACY_TAX_DATABASE_URL is required")
  end

  it "fails boot with a production bucket or a mail key, naming the setting only" do
    _output, error, status = boot(rehearsal_env.merge("TAX_DOCUMENTS_BUCKET" => "cornerstone-tax-documents-prod-usw2"), "puts :booted")
    expect(status.success?).to be(false)
    expect(error).to include("TAX_DOCUMENTS_BUCKET must name a rehearsal bucket")

    _output, error, status = boot(rehearsal_env.merge("RESEND_API_KEY" => "re_synthetic_0001"), "puts :booted")
    expect(status.success?).to be(false)
    expect(error).to include("Remove RESEND_API_KEY for DEPLOYMENT_ENV=rehearsal").and(exclude("re_synthetic_0001"))
  end
end
