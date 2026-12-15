# frozen_string_literal: true

require "rails_helper"
require "rake"

# p4.07 (#999): the Staff Time History rehearsal task refuses before it opens
# the snapshot, with nothing on stdout, and otherwise prints only the
# report's counts-only JSON.
RSpec.describe "operations:tax_migration:rehearse_time_history" do
  let(:task) { Rake::Task["operations:tax_migration:rehearse_time_history"] }
  let(:phone_clock) { Timekeeping::PhoneClock::SWITCH_KEY }
  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization, payroll_environment: "live") }
  let(:operator) { create(:user, organization: organization, company: company, role: :org_admin) }
  let(:env) do
    { "DEPLOYMENT_ENV" => "rehearsal", "TAX_REHEARSAL_MODE" => "isolated_oregon", "TAX_DATABASE_REGION" => "aws-us-west-2",
      "TAX_STORAGE_REGION" => "us-west-2", "TAX_DOCUMENTS_BUCKET" => "tax-documents-rehearsal-usw2",
      "ORGANIZATION_ID" => organization.id.to_s, "OPERATOR_USER_ID" => operator.id.to_s,
      "LEGACY_TAX_DATABASE_URL" => "postgresql://reader:snapshot-pass@tax-snapshot.invalid/tax",
      "LEGACY_TAX_S3_BUCKET" => "legacy-tax-documents-snapshot", "LEGACY_TAX_S3_REGION" => "ap-southeast-2",
      "PRODUCTION_DATABASE_HOSTS" => "ep-production-000004.us-west-2.aws.neon.tech",
      "DATABASE_URL" => "postgresql://payroll@ep-rehearsal-000003.us-west-2.aws.neon.tech/payroll_rehearsal" }
  end
  let!(:process_env) do
    ENV.to_h.except("PORTAL_EMAIL_NOTIFICATIONS_ENABLED", "COMPANY_ID", "RLS_DATABASE_URL", "MIGRATION_DATABASE_URL", *env.keys)
  end
  let!(:loggers) { [ Rails.logger, ActiveRecord::Base.logger, ActiveJob::Base.logger ] }

  before do
    Rails.application.load_tasks unless Rake::Task.task_defined?("operations:tax_migration:rehearse_time_history")
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    allow(RlsDatabase).to receive(:verify_isolated_runtime!).and_return(true)
  end

  after { Rails.logger, ActiveRecord::Base.logger, ActiveJob::Base.logger = loggers }

  def invoke(values)
    stub_const("ENV", process_env.merge(values.compact))
    task.reenable
    task.invoke
  end

  # The live practice company with Phone clock on, turned on through the
  # rehearsal exception.
  def practice_company!
    stub_const("ENV", process_env.merge(env))
    TenantScope.as_system(reason: "Designate the practice company for the spec") do
      setting = ClientProfitabilitySetting.for(organization)
      setting.practice_company = company
      setting.save!
    end
    TenantScope.with_company(company.id) do
      Timekeeping::PolicySettings.record_wording_approval!(company: company, actor: operator, note: "Client approved the wording",
        expected_version: Timekeeping::PolicySettings.for(company).version,
        expected_wording_revision: Timekeeping::PolicySettings::KIOSK_WORDING_REVISION)
      ModuleSwitch.turn_on_for_rehearsal!(company, actor: operator, expected_id: nil)
    end
  end

  # [stdout, stderr] of one run that exits non-zero, or of a successful one.
  def run_task(values, exits: false)
    stdout = StringIO.new
    stderr = StringIO.new
    previous = [ $stdout, $stderr ]
    begin
      $stdout = stdout
      $stderr = stderr
      Rails.logger = ActiveSupport::TaggedLogging.logger($stdout)
      ActiveRecord::Base.logger = Rails.logger
      if exits
        expect { invoke(values) }.to raise_error(SystemExit)
      else
        invoke(values)
      end
    ensure
      $stdout, $stderr = previous
    end
    [ stdout.string, stderr.string ]
  end

  describe "before it opens the snapshot" do
    before { expect(TaxMigration::PostgresSource).not_to receive(:open) }

    def refuses(message, values = env)
      stdout, stderr = run_task(values, exits: true)
      expect(stdout).to be_empty
      expect(stderr).to match(message)
      expect(stderr).not_to include("snapshot-pass", "tax-snapshot.invalid", "neon.tech")
    end

    it "refuses outside the isolated Oregon rehearsal, or with a setting missing" do
      practice_company!
      [ "production", "staging", "local", nil ].each do |deployment|
        refuses(/refused \(TaxMigration::Refused\): DEPLOYMENT_ENV must be rehearsal/, env.merge("DEPLOYMENT_ENV" => deployment))
      end
      refuses(/TAX_REHEARSAL_MODE must be isolated_oregon/, env.merge("TAX_REHEARSAL_MODE" => nil))
      refuses(/needs PRODUCTION_DATABASE_HOSTS set/, env.merge("PRODUCTION_DATABASE_HOSTS" => nil))
      refuses(/needs PRODUCTION_DATABASE_HOSTS set/,
        env.merge("DATABASE_URL" => "postgresql://payroll@ep-production-000004.us-west-2.aws.neon.tech/payroll"))
      refuses(/needs ORGANIZATION_ID, OPERATOR_USER_ID/, env.except("ORGANIZATION_ID", "OPERATOR_USER_ID"))
    end

    it "refuses a company that isn't the practice company, Phone clock off and an operator who can't administer it" do
      practice_company!
      other = create(:company, organization: organization, payroll_environment: "live")
      refuses(/COMPANY_ID must be the organization's practice company/, env.merge("COMPANY_ID" => other.id.to_s))
      refuses(/needs COMPANY_ID to be a company in ORGANIZATION_ID/, env.merge("COMPANY_ID" => create(:company).id.to_s))
      refuses(/can't administer the practice company/,
        env.merge("OPERATOR_USER_ID" => create(:user, organization: organization, company: nil, role: :tax_only).id.to_s))

      activation = TenantScope.with_company(company.id) { CompanyModuleSwitch.open.find_by!(company_id: company.id, key: phone_clock) }
      TenantScope.with_company(company.id) do
        ModuleSwitch.turn_off!(company, phone_clock, actor: operator, expected_id: activation.id, reason: "Rehearsal reset")
      end
      refuses(/Turn on Phone clock for the practice company first/)
    end
  end

  it "imports from the snapshot and prints only the counts-only JSON on stdout" do
    practice_company!
    snapshot = TaxMigrationTimeHistoryFixture.build
    expect(TaxMigration::PostgresSource).to receive(:open).with(env["LEGACY_TAX_DATABASE_URL"]).and_yield(snapshot.source)

    stdout, stderr = run_task(env.merge("COMPANY_ID" => company.id.to_s))

    report = JSON.parse(stdout)
    expect(report).to include("mode" => "isolated_oregon", "organization_id" => organization.id, "company_id" => company.id,
      "ok" => true, "status" => "completed", "chunks_applied" => 1, "entries_exported" => 2)
    expect(stderr).to include(TaxMigration::RehearsalTimeHistoryImport::ACTION)
    secrets = [ "example.test", "Example.test", "Preparer", "Reviewer", "Fixture Business Co", "Reconcile bank",
      TaxMigrationTimeHistoryFixture::CORRECTION, "rex_p407", "tax-sth-", "snapshot-pass", "tax-snapshot.invalid", "neon.tech" ]
    secrets.each { |secret| expect(stdout).not_to include(secret) }
    expect(stderr).not_to include("snapshot-pass")
  end

  it "keeps a failed chunk's error message, which can carry row values, off stderr" do
    practice_company!
    marker = "pii.marker@example.test 954321877"
    allow(TaxMigration::PostgresSource).to receive(:open).and_yield(TaxMigrationTimeHistoryFixture.build.source)
    allow_any_instance_of(Timekeeping::StaffTimeHistory::ChunkWriter).to receive(:entry!)
      .and_raise(ActiveRecord::StatementInvalid, "PG::CheckViolation: failing row contains (#{marker})")

    stdout, stderr = run_task(env, exits: true)

    expect(stdout).to be_empty
    expect(stderr).to match(/^Staff time history rehearsal failed \(ActiveRecord::StatementInvalid\)$/)
    expect(stderr).to match(/\[StaffTimeHistory\] chunk for import \d+ failed: ActiveRecord::StatementInvalid$/)
    expect(stderr).not_to include("pii.marker", "954321877", "failing row")
  end

  it "prints only the error class, and a reason only when it is plain words" do
    practice_company!
    allow(TaxMigration::PostgresSource).to receive(:open)
      .and_raise(TaxMigration::SourceError, "row for preparer.alpha@example.test failed 954321877")
    stdout, stderr = run_task(env, exits: true)
    expect(stdout).to be_empty
    expect(stderr).to match(/^Staff time history rehearsal refused \(TaxMigration::SourceError\): message withheld$/)
    expect(stderr).not_to include("preparer.alpha", "954321877")

    allow(TaxMigration::PostgresSource).to receive(:open).and_raise(PG::ConnectionBad, "could not connect to tax-snapshot.invalid")
    stdout, stderr = run_task(env, exits: true)
    expect(stdout).to be_empty
    expect(stderr).to match(/^Staff time history rehearsal failed \(PG::ConnectionBad\)$/)
    expect(stderr).not_to include("tax-snapshot.invalid")
  end

  describe "operations:tax_migration:enable_rehearsal_phone_clock" do
    let(:enable_task) { Rake::Task["operations:tax_migration:enable_rehearsal_phone_clock"] }

    before do
      Rails.application.load_tasks unless Rake::Task.task_defined?("operations:tax_migration:enable_rehearsal_phone_clock")
      TenantScope.as_system(reason: "Designate the practice company for the spec") do
        setting = ClientProfitabilitySetting.for(organization)
        setting.practice_company = company
        setting.save!
      end
      TenantScope.with_company(company.id) do
        Timekeeping::PolicySettings.record_wording_approval!(company: company, actor: operator, note: "Client approved the wording",
          expected_version: Timekeeping::PolicySettings.for(company).version,
          expected_wording_revision: Timekeeping::PolicySettings::KIOSK_WORDING_REVISION)
      end
    end

    def enable(values)
      stub_const("ENV", process_env.merge(values.compact))
      enable_task.reenable
      stdout = StringIO.new
      stderr = StringIO.new
      previous = [ $stdout, $stderr ]
      begin
        $stdout = stdout
        $stderr = stderr
        yield
      ensure
        $stdout, $stderr = previous
      end
      [ stdout.string, stderr.string ]
    end

    it "turns Phone clock on for the practice company without a Clerk second factor, and says so on the audit entry" do
      stdout, = enable(env) { enable_task.invoke }

      report = JSON.parse(stdout)
      expect(report).to include("ok" => true, "company_id" => company.id)
      activation = CompanyModuleSwitch.find(report.fetch("activation_id"))
      expect(activation).to be_open
      expect(TenantScope.with_company(company.id) { ModuleSwitch.on?(company, phone_clock) }).to be(true)
      expect(AuditLog.find_by!(action: "module_switch#turned_on", record_id: activation.id).metadata)
        .to include("second_factor_waived_for_rehearsal" => true)
    end

    it "is safe to run again" do
      enable(env) { enable_task.invoke }
      stdout, = enable(env) { enable_task.invoke }
      expect(JSON.parse(stdout)).to include("ok" => true)
      expect(CompanyModuleSwitch.where(company_id: company.id, key: phone_clock).count).to eq(1)
    end

    it "refuses outside the isolated rehearsal and writes nothing" do
      [ "production", "staging", "local", nil ].each do |deployment|
        expect { enable(env.merge("DEPLOYMENT_ENV" => deployment)) { enable_task.invoke } }.to raise_error(SystemExit)
      end
      expect { enable(env.merge("PRODUCTION_DATABASE_HOSTS" => nil)) { enable_task.invoke } }.to raise_error(SystemExit)
      expect(CompanyModuleSwitch.where(company_id: company.id, key: phone_clock)).to be_empty
    end

    it "refuses an organization with no practice company" do
      TenantScope.as_system(reason: "Spec: clear the practice company") do
        ClientProfitabilitySetting.for(organization).tap { |setting| setting.practice_company = nil }.save!
      end
      expect { enable(env) { enable_task.invoke } }.to raise_error(SystemExit)
      expect(CompanyModuleSwitch.where(company_id: company.id, key: phone_clock)).to be_empty
    end
  end
end
