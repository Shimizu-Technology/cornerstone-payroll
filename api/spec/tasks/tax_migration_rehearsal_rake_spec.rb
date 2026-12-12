# frozen_string_literal: true

require "rails_helper"
require "rake"

# p4.07 (#999): the rehearsal task refuses before it connects to anything,
# and prints only the report's JSON.
RSpec.describe "operations:tax_migration:rehearse" do
  let(:task) { Rake::Task["operations:tax_migration:rehearse"] }
  let(:organization) { create(:organization) }
  let(:operator) { create(:user, organization: organization, company: nil, role: :tax_only) }
  let(:env) do
    { "TAX_REHEARSAL_MODE" => "isolated_oregon", "TAX_DATABASE_REGION" => "aws-us-west-2",
      "TAX_DOCUMENTS_BUCKET" => "tax-documents-rehearsal-usw2", "ORGANIZATION_ID" => organization.id.to_s,
      "OPERATOR_USER_ID" => operator.id.to_s, "LEGACY_TAX_DATABASE_URL" => "postgresql://reader:snapshot-pass@tax-snapshot.invalid/tax",
      "LEGACY_TAX_S3_BUCKET" => "legacy-tax-documents-snapshot", "LEGACY_TAX_S3_REGION" => "us-west-2",
      "LEGACY_TAX_S3_ACCESS_KEY_ID" => "AKIASYNTHETICSPEC01", "LEGACY_TAX_S3_SECRET_ACCESS_KEY" => "synthetic-secret-key-0001",
      "LEGACY_TAX_ENCRYPTION_PRIMARY_KEY" => TaxMigrationFixture::LEGACY_PRIMARY_KEY,
      "LEGACY_TAX_ENCRYPTION_SALT" => TaxMigrationFixture::LEGACY_SALT }
  end

  before do
    Rails.application.load_tasks unless Rake::Task.task_defined?("operations:tax_migration:rehearse")
  end

  let!(:process_env) { ENV.to_h.except("PORTAL_EMAIL_NOTIFICATIONS_ENABLED") }

  def invoke(values)
    stub_const("ENV", process_env.merge(values))
    task.reenable
    task.invoke
  end

  it "refuses before it opens the snapshot or the legacy bucket" do
    expect(TaxMigration::PostgresSource).not_to receive(:open)
    expect(Aws::S3::Client).not_to receive(:new)

    expect { invoke(env.merge("TAX_REHEARSAL_MODE" => "production")) }
      .to raise_error(SystemExit).and output(/refused: TAX_REHEARSAL_MODE must be isolated_oregon/).to_stderr
    expect { invoke(env.except("LEGACY_TAX_S3_SECRET_ACCESS_KEY")) }
      .to raise_error(SystemExit).and output(/needs LEGACY_TAX_S3_SECRET_ACCESS_KEY/).to_stderr
  end

  it "prints only the report's JSON and exits non-zero when a step failed" do
    report = TaxMigration::RehearsalRunner::Report.new(organization_id: organization.id,
      steps: { "pass_1" => { "ok" => false, "error" => "TaxMigration::SourceError", "message" => "The cornerstone-tax snapshot has no clients table" } },
      expected: TaxMigration::RehearsalRunner::STEPS, timings: { "pass_1" => 12 })
    source = instance_double(TaxMigration::PostgresSource)
    expect(TaxMigration::PostgresSource).to receive(:open).with(env["LEGACY_TAX_DATABASE_URL"]).and_yield(source)
    expect(TaxMigration::RehearsalRunner).to receive(:new)
      .with(hash_including(organization: organization, operator: operator, source: source, verify_native_readers: false))
      .and_return(instance_double(TaxMigration::RehearsalRunner, run!: report))

    expect { invoke(env) }.to raise_error(SystemExit)
      .and output("#{JSON.pretty_generate(report.to_h)}\n").to_stdout
      .and output("Tax migration rehearsal failed: see the report above.\n").to_stderr
  end
end
