# frozen_string_literal: true

require "rails_helper"
require "rake"

# p4.07 (#999): the rehearsal task refuses before it opens the snapshot or
# the legacy bucket, and prints only the report's JSON on stdout.
RSpec.describe "operations:tax_migration:rehearse" do
  let(:task) { Rake::Task["operations:tax_migration:rehearse"] }
  let(:organization) { create(:organization) }
  let(:operator) { create(:user, organization: organization, company: nil, role: :tax_only) }
  let(:env) do
    { "DEPLOYMENT_ENV" => "rehearsal", "TAX_REHEARSAL_MODE" => "isolated_oregon", "TAX_DATABASE_REGION" => "aws-us-west-2",
      "TAX_STORAGE_REGION" => "us-west-2", "TAX_DOCUMENTS_BUCKET" => "tax-documents-rehearsal-usw2",
      "ORGANIZATION_ID" => organization.id.to_s, "OPERATOR_USER_ID" => operator.id.to_s,
      "LEGACY_TAX_DATABASE_URL" => "postgresql://reader:snapshot-pass@tax-snapshot.invalid/tax",
      "LEGACY_TAX_S3_BUCKET" => "legacy-tax-documents-snapshot", "LEGACY_TAX_S3_REGION" => "ap-southeast-2",
      "LEGACY_TAX_S3_ACCESS_KEY_ID" => "AKIASYNTHETICSPEC01", "LEGACY_TAX_S3_SECRET_ACCESS_KEY" => "synthetic-secret-key-0001",
      "LEGACY_TAX_ENCRYPTION_PRIMARY_KEY" => TaxMigrationFixture::LEGACY_PRIMARY_KEY,
      "LEGACY_TAX_ENCRYPTION_SALT" => TaxMigrationFixture::LEGACY_SALT }
  end
  let!(:process_env) { ENV.to_h.except("PORTAL_EMAIL_NOTIFICATIONS_ENABLED") }
  let!(:loggers) { [ Rails.logger, ActiveRecord::Base.logger, ActiveJob::Base.logger ] }

  before do
    Rails.application.load_tasks unless Rake::Task.task_defined?("operations:tax_migration:rehearse")
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    allow(RlsDatabase).to receive(:verify_isolated_runtime!).and_return(true)
  end

  after { Rails.logger, ActiveRecord::Base.logger, ActiveJob::Base.logger = loggers }

  def invoke(values)
    stub_const("ENV", process_env.merge(values))
    task.reenable
    task.invoke
  end

  def ready_firm!
    TenantScope.as_system(reason: "Grant Tax admin access for the spec") do
      TaxStaffAccessGrant.create!(organization: organization, user: operator, tax_role: "admin", status: "active",
        granted_at: Time.current)
      OrganizationModuleSwitch.create!(organization: organization, key: OrganizationModuleSwitch::TAX_PRACTICE_CLIENT_PORTAL_KEY,
        turned_on_at: Time.current)
    end
  end

  def refuses(message, values = env)
    expect { invoke(values) }.to raise_error(SystemExit).and output(message).to_stderr
  end

  describe "before it opens the snapshot or the legacy bucket" do
    before do
      expect(TaxMigration::PostgresSource).not_to receive(:open)
      expect(Aws::S3::Client).not_to receive(:new)
    end

    it "refuses a setting that isn't an isolated Oregon rehearsal, or a missing one" do
      refuses(/refused \(TaxMigration::Refused\): TAX_REHEARSAL_MODE must be isolated_oregon/,
        env.merge("TAX_REHEARSAL_MODE" => "production"))
      refuses(/DEPLOYMENT_ENV must be rehearsal/, env.merge("DEPLOYMENT_ENV" => "production"))
      refuses(/TAX_STORAGE_REGION must be us-west-2/, env.merge("TAX_STORAGE_REGION" => "ap-southeast-2"))
      refuses(/needs LEGACY_TAX_S3_SECRET_ACCESS_KEY/, env.except("LEGACY_TAX_S3_SECRET_ACCESS_KEY"))
    end

    it "refuses an inactive organization, an operator who isn't firm staff, and a runtime that doesn't verify" do
      ready_firm!
      organization.update_columns(status: "inactive")
      refuses(/active destination organization/)
      organization.update_columns(status: "active")

      employee = create(:user, organization: organization, company: create(:company, organization: organization), role: :employee)
      refuses(/active firm staff operator/, env.merge("OPERATOR_USER_ID" => employee.id.to_s))
      ungranted = create(:user, organization: organization, company: nil, role: :tax_only)
      refuses(/active Tax admin grant/, env.merge("OPERATOR_USER_ID" => ungranted.id.to_s))

      allow(RlsDatabase).to receive(:verify_isolated_runtime!)
        .and_raise(RlsDatabase::IsolatedRuntimeNotReadyError, "legacy_tax_id_mappings must FORCE row level security")
      refuses(/legacy_tax_id_mappings must FORCE row level security/)
    end
  end

  it "prints only the report's JSON on stdout, even with the production logger on stdout, and exits non-zero on a failed step" do
    ready_firm!
    report = TaxMigration::RehearsalRunner::Report.new(organization_id: organization.id,
      steps: { "pass_1" => { "ok" => false, "error_class" => "TaxMigration::SourceError",
                             "message" => "The cornerstone-tax snapshot has no clients table" } },
      expected: TaxMigration::RehearsalRunner::STEPS, timings: { "pass_1" => 12 })
    source = instance_double(TaxMigration::PostgresSource)
    expect(TaxMigration::PostgresSource).to receive(:open).with(env["LEGACY_TAX_DATABASE_URL"]).and_yield(source)
    runner = instance_double(TaxMigration::RehearsalRunner)
    allow(runner).to receive(:run!) do
      PayrollTelemetry.log(:info, "tax_migration_rehearsal", organization_id: organization.id, ok: false)
      ActiveRecord::Base.connection.select_value("SELECT 1")
      report
    end
    expect(TaxMigration::RehearsalRunner).to receive(:new)
      .with(hash_including(organization: organization, operator: operator, source: source, verify_native_readers: false))
      .and_return(runner)

    stdout = StringIO.new
    stderr = StringIO.new
    previous = [ $stdout, $stderr ]
    begin
      $stdout = stdout
      $stderr = stderr
      Rails.logger = ActiveSupport::TaggedLogging.logger($stdout)
      ActiveRecord::Base.logger = Rails.logger
      expect { invoke(env) }.to raise_error(SystemExit)
    ensure
      $stdout, $stderr = previous
    end

    expect(stdout.string).to eq("#{JSON.pretty_generate(report.to_h)}\n")
    expect(JSON.parse(stdout.string)).to include("ok" => false)
    expect(stderr.string).to include("tax_migration_rehearsal", "Tax migration rehearsal failed: see the report above.")
    [ stdout.string, stderr.string ].each do |text|
      expect(text).not_to include("snapshot-pass", "synthetic-secret-key-0001", "tax-snapshot.invalid", TaxMigrationFixture::LEGACY_SALT)
    end
  end

  it "prints only the error class, and a reason only when it is plain words" do
    ready_firm!
    allow(TaxMigration::PostgresSource).to receive(:open)
      .and_raise(TaxMigration::SourceError, "row for taxpayer.one@example.test failed 954321877")
    refuses(a_string_matching(/^Tax migration rehearsal refused \(TaxMigration::SourceError\): message withheld$/)
      .and(satisfy { |text| !text.include?("taxpayer.one") && !text.include?("954321877") }))

    allow(TaxMigration::PostgresSource).to receive(:open).and_raise(PG::ConnectionBad, "could not connect to tax-snapshot.invalid")
    refuses(a_string_matching(/^Tax migration rehearsal failed \(PG::ConnectionBad\)$/)
      .and(satisfy { |text| !text.include?("tax-snapshot.invalid") }))
  end
end
