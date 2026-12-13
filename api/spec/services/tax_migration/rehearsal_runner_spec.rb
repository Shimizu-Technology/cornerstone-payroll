# frozen_string_literal: true

require "rails_helper"

# p4.07 (#999): the isolated Oregon rehearsal. Every guard refuses before a
# row, object or email moves; a full synthetic run covers both migration
# passes, the p4.04 backfill, the p4.06 dry run and the p4.05 reader check,
# and reports counts only; a failed step stops the steps after it.
RSpec.describe TaxMigration::RehearsalRunner, :rls do
  include EnforcedRlsHelpers
  include ActiveJob::TestHelper
  include PracticeChoicesHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:organization) { create(:organization) }
  let!(:operator) { create(:user, organization: organization, company: nil, role: :tax_only) }
  let(:storage_root) { Pathname(Dir.mktmpdir("tax-rehearsal-storage")) }
  let(:database) { ActiveRecord::Base.connection_db_config.configuration_hash }
  let(:env) do
    { "DEPLOYMENT_ENV" => "rehearsal", "TAX_REHEARSAL_MODE" => "isolated_oregon", "PORTAL_EMAIL_NOTIFICATIONS_ENABLED" => "false",
      "TAX_DATABASE_REGION" => "aws-us-west-2", "TAX_STORAGE_REGION" => "us-west-2",
      "TAX_DOCUMENTS_BUCKET" => "tax-documents-rehearsal-usw2", "LEGACY_TAX_S3_BUCKET" => "legacy-tax-documents-snapshot",
      "LEGACY_TAX_S3_REGION" => "ap-southeast-2",
      "LEGACY_TAX_DATABASE_URL" => "postgresql://snapshot-reader:snapshot-pass@tax-snapshot.invalid:5432/tax_snapshot" }
  end
  let(:steps) { %w[enum_audit pass_1 pass_2 payroll_backfill portal_onboarding_dry_run native_readers] }
  let(:audit_ok) { { "ok" => true, "columns_checked" => 36, "unmapped" => {} } }

  before do
    stub_const("TaxDocumentStorage::LOCAL_ROOT", storage_root)
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    RlsDatabase.reset_isolated_runtime_cache!
  end

  after do
    FileUtils.rm_rf(storage_root)
    RlsDatabase.reset_isolated_runtime_cache!
  end

  def rehearsal(snapshot, organization: self.organization, operator: self.operator, env: self.env, **options)
    described_class.new(organization: organization, operator: operator, source: snapshot.source, objects: snapshot.objects,
      bank_decryptor: snapshot.decryptor, env: env, **options)
  end

  def stored_files
    Dir.glob(storage_root.join("**/*")).select { |path| File.file?(path) }
  end

  def tax_system(&)
    TenantScope.as_tax_system(reason: "Inspect the rehearsal", actor: "spec", &)
  end

  # Grant-linked Payroll logins for legacy staff 1-3 and 6; the operator is
  # legacy admin 1, with the Tax admin grant the portal campaign needs.
  def bound_staff
    logins = { admin: operator, employee: nil, placeholder: nil, stale: nil }.to_h do |key, user|
      user ||= create(:user, organization: organization, company: nil, role: :tax_only)
      grant = TenantScope.as_system(reason: "Grant Tax staff access for the spec") do
        TaxStaffAccessGrant.create!(organization: organization, user: user, tax_role: key == :admin ? "admin" : "employee",
          status: "active", granted_at: Time.current)
      end
      [ key, [ user.id, grant.id ] ]
    end
    { payroll_user_ids: logins.transform_values(&:first), payroll_grant_ids: logins.transform_values(&:last) }
  end

  # Payroll hours already imported under legacy client, user, category and
  # task IDs, and legacy time entries 1 and 2 imported as native Staff Time
  # History (#841), for the backfill and the native reader check.
  def seed_work_hours!
    company = demo_company_for(organization, "p407-rehearsal")
    refresh_practice_choices!(company)
    manifest, chunks = history_export([ history_chunk("p407-history", 0, entries: [ history_entry(1), history_entry(2) ]) ],
      export_id: "p407-history")
    import_history!(company, create(:user, role: :org_admin, organization: organization, company: company), manifest, chunks)
    import = WorkHourImport.create!(organization: organization, status: "succeeded", trigger: "manual",
      range_start: Date.new(2026, 1, 1), range_end: Date.new(2026, 1, 31))
    [ 1, 3 ].each do |client_id|
      WorkHourClientLink.create!(organization: organization, tax_client_id: client_id, disposition: "internal",
        tax_client_name: "Legacy client #{client_id}")
    end
    [ 2, 4 ].each do |user_id|
      WorkHourStaffLink.create!(organization: organization, tax_user_id: user_id, disposition: "no_payroll",
        email: "legacy#{user_id}@example.test")
    end
    [ [ 2, 1, 1 ], [ 4, 3, 2 ] ].each do |user_id, client_id, entry_id|
      WorkHourRow.create!(organization: organization, work_hour_import: import, tax_user_id: user_id, tax_client_id: client_id,
        category_id: 2, task_id: 3, client_name: "Legacy client #{client_id}", approval_state: "approved", hours: 1.5,
        work_date: Date.new(2026, 1, 10), entry_ids: [ entry_id ])
    end
  end

  # The operator's Tax admin grant and the client portal, which ready!
  # checks before anything is opened.
  def ready_firm!
    TenantScope.as_system(reason: "Grant Tax admin access for the spec") do
      TaxStaffAccessGrant.create!(organization: organization, user: operator, tax_role: "admin", status: "active",
        granted_at: Time.current)
    end
    client_portal_on!
  end

  def business_state
    tax = tax_system do
      [ TaxClient, PracticeServiceType, PracticeServiceTask, TaxClientAccountLink ].to_h do |model|
        [ model.name, model.for_organization(organization).order(:id).map(&:attributes) ]
      end
    end
    payroll = TenantScope.as_system(reason: "Inspect the rehearsal") do
      [ WorkHourClientLink, WorkHourStaffLink, WorkHourRow, OrganizationModuleSwitch ].to_h do |model|
        [ model.name, model.where(organization_id: organization.id).order(:id).map(&:attributes) ]
      end
    end
    tax.merge(payroll)
  end

  def audit_entries
    tax_system { TaxAuditLog.where(organization_id: organization.id).order(:id).pluck(:id, :event_category) }
  end

  def client_portal_on!
    TenantScope.as_system(reason: "Turn on the client portal for the spec") do
      OrganizationModuleSwitch.create!(organization: organization, key: OrganizationModuleSwitch::TAX_PRACTICE_CLIENT_PORTAL_KEY,
        turned_on_at: Time.current)
    end
  end

  describe "guards" do
    let(:snapshot) { TaxMigrationFixture.build(large_documents: false) }

    # Refused with message before the snapshot, the legacy bucket or the
    # migration is touched.
    def refuses(message, organization: self.organization, preflight: organization == self.organization, operator: self.operator,
                **changes)
      changed = env.merge(changes.transform_keys(&:to_s)).compact
      expect(snapshot.source).not_to receive(:rows)
      expect(snapshot.objects).not_to receive(:each_chunk)
      expect(TaxMigration::Runner).not_to receive(:new)
      expect { rehearsal(snapshot, organization: organization, operator: operator, env: changed).run! }
        .to raise_error(TaxMigration::Refused, message)
      expect { described_class.ready!(organization: organization, operator: operator, env: changed) }
        .to raise_error(TaxMigration::Refused, message)
      expect { described_class.preflight!(changed) }.to raise_error(TaxMigration::Refused, message) if preflight
    end

    it "refuses outside DEPLOYMENT_ENV=rehearsal" do
      [ nil, "production", "staging", "local" ].each do |deployment|
        refuses(/DEPLOYMENT_ENV must be rehearsal/, DEPLOYMENT_ENV: deployment)
      end
    end

    it "refuses anything but the isolated Oregon mode" do
      [ nil, "", "isolated", "ISOLATED_OREGON", "production" ].each do |mode|
        refuses(/TAX_REHEARSAL_MODE must be isolated_oregon/, TAX_REHEARSAL_MODE: mode)
      end
    end

    it "refuses while portal email is on" do
      [ "true", "1", "YES", " yes " ].each do |value|
        refuses(/PORTAL_EMAIL_NOTIFICATIONS_ENABLED off/, PORTAL_EMAIL_NOTIFICATIONS_ENABLED: value)
      end
    end

    it "refuses a database or document storage region other than Oregon" do
      [ nil, "aws-ap-southeast-1", "us-west-2" ].each do |region|
        refuses(/TAX_DATABASE_REGION must be aws-us-west-2/, TAX_DATABASE_REGION: region)
      end
      [ nil, "ap-southeast-2", "us-east-1", "aws-us-west-2" ].each do |region|
        refuses(/TAX_STORAGE_REGION must be us-west-2/, TAX_STORAGE_REGION: region)
      end
      refuses(/Remove TAX_STORAGE_ENDPOINT/, TAX_STORAGE_ENDPOINT: "https://storage.example.test")
    end

    it "refuses a production, shared, legacy, unmarked or missing document bucket" do
      refuses(/TAX_DOCUMENTS_BUCKET is required/, TAX_DOCUMENTS_BUCKET: nil)
      refuses(/LEGACY_TAX_S3_BUCKET is required/, LEGACY_TAX_S3_BUCKET: " ")
      RehearsalDeployment::PRODUCTION_BUCKETS.each do |bucket|
        refuses(/TAX_DOCUMENTS_BUCKET must name a rehearsal bucket/, TAX_DOCUMENTS_BUCKET: bucket)
        refuses(/TAX_QUARANTINE_BUCKET must name a rehearsal bucket/, TAX_QUARANTINE_BUCKET: bucket)
      end
      refuses(/TAX_DOCUMENTS_BUCKET must name a rehearsal bucket/, TAX_DOCUMENTS_BUCKET: "tax-documents-staging")
      refuses(/TAX_DOCUMENTS_BUCKET must not be the legacy bucket/, TAX_DOCUMENTS_BUCKET: "Legacy-Rehearsal",
        LEGACY_TAX_S3_BUCKET: "legacy-rehearsal")
      %w[R2_BUCKET_NAME BACKUP_S3_BUCKET].each do |name|
        refuses(/TAX_DOCUMENTS_BUCKET must not be a production or shared bucket/, name => "tax-documents-rehearsal-usw2")
      end
      stub_const("RehearsalDeployment::PRODUCTION_BUCKETS", [ "tax-documents-rehearsal-usw2" ])
      refuses(/TAX_DOCUMENTS_BUCKET must not be a production or shared bucket/)
    end

    it "refuses a snapshot URL that names Payroll's own database" do
      host = database[:host].presence || "localhost"
      port = database[:port] || 5432
      refuses(/LEGACY_TAX_DATABASE_URL is required/, LEGACY_TAX_DATABASE_URL: nil)
      refuses(/must name its database/, LEGACY_TAX_DATABASE_URL: "postgresql://tax-snapshot.invalid:5432")
      refuses(/couldn't be read/, LEGACY_TAX_DATABASE_URL: "postgresql://[broken")
      refuses(/must not be Payroll's own database/,
        LEGACY_TAX_DATABASE_URL: "postgresql://reader@#{host.upcase}:#{port}/#{database[:database].upcase}")
      refuses(/must not be Payroll's own database/, LEGACY_TAX_DATABASE_URL: "host=#{host} port=#{port} dbname=#{database[:database]}")
      refuses(/must not be Payroll's own database/, DATABASE_URL: "postgresql://db.invalid/payroll_rehearsal",
        LEGACY_TAX_DATABASE_URL: "postgres://reader@DB.invalid:5432/payroll_rehearsal?sslmode=require")
    end

    it "treats a Neon pooled host as its direct endpoint across every Payroll database setting" do
      direct = "postgresql://reader@ep-quiet-tree-000001.us-west-2.aws.neon.tech/payroll_rehearsal?sslmode=require"
      %w[DATABASE_URL RLS_DATABASE_URL MIGRATION_DATABASE_URL].each do |name|
        refuses(/must not be Payroll's own database/, LEGACY_TAX_DATABASE_URL: direct,
          name => "postgresql://payroll@ep-quiet-tree-000001-pooler.us-west-2.aws.neon.tech/payroll_rehearsal")
      end
      expect do
        described_class.preflight!(env.merge("LEGACY_TAX_DATABASE_URL" => direct,
          "DATABASE_URL" => "postgresql://payroll@ep-other-tree-000002-pooler.us-west-2.aws.neon.tech/payroll_rehearsal"))
      end.not_to raise_error
    end

    it "refuses a snapshot on a production database host or a production legacy bucket" do
      refuses(/LEGACY_TAX_DATABASE_URL must not be on PRODUCTION_DATABASE_HOSTS/,
        PRODUCTION_DATABASE_HOSTS: "ep-production-000004.us-west-2.aws.neon.tech",
        LEGACY_TAX_DATABASE_URL: "postgresql://reader@ep-production-000004.us-west-2.aws.neon.tech/tax_snapshot")
      refuses(/LEGACY_TAX_S3_BUCKET must not be a production or shared bucket/,
        LEGACY_TAX_S3_BUCKET: "cornerstone-tax-backups-prod-usw2")
      refuses(/LEGACY_TAX_S3_BUCKET must not be a production or shared bucket/,
        LEGACY_TAX_S3_BUCKET: "payroll-shared-files", TAX_BACKUP_S3_BUCKET: "payroll-shared-files")
    end

    it "refuses a pooled snapshot URL, whose session settings wouldn't hold" do
      [ "postgresql://reader@ep-quiet-tree-000001-pooler.us-west-2.aws.neon.tech/tax_snapshot",
        "postgresql://reader@snapshot.pooler.example.test/tax_snapshot",
        "postgresql://reader@tax-snapshot.invalid:6543/tax_snapshot",
        "host=ep-quiet-tree-000001-pooler.us-west-2.aws.neon.tech dbname=tax_snapshot" ].each do |url|
        refuses(/must be a direct \(unpooled\) endpoint/, LEGACY_TAX_DATABASE_URL: url)
      end
    end

    it "refuses a demo or inactive organization, and an operator who isn't active firm staff with a Tax admin grant" do
      refuses(/demo organization/, organization: create(:organization, demo: true))
      inactive = create(:organization)
      inactive.update_columns(status: "inactive")
      refuses(/active destination organization/, organization: inactive, preflight: false)

      refuses(/active Tax admin grant/, preflight: false)
      ready_firm!
      operator.update_columns(active: false)
      refuses(/active firm staff operator/, preflight: false)
      operator.update_columns(active: true, role: User.roles.fetch("tax_client"))
      refuses(/active firm staff operator/, preflight: false)
      refuses(/active firm staff operator/, preflight: false, operator: create(:user, organization: organization, company: create(:company, organization: organization), role: :employee))
    end

    it "refuses with the client portal off, the RLS guard off, or an isolated Tax runtime that doesn't verify" do
      TenantScope.as_system(reason: "Grant Tax admin access for the spec") do
        TaxStaffAccessGrant.create!(organization: organization, user: operator, tax_role: "admin", status: "active",
          granted_at: Time.current)
      end
      refuses(/client_portal first/, preflight: false)
      client_portal_on!

      allow(RlsContextGuard).to receive(:mode).and_return("off")
      refuses(/RLS context guard on/, preflight: false)
      allow(RlsContextGuard).to receive(:mode).and_return("raise")

      allow(RlsDatabase).to receive(:verify_isolated_runtime!)
        .and_raise(RlsDatabase::IsolatedRuntimeNotReadyError, "legacy_tax_id_mappings must FORCE row level security")
      refuses(/legacy_tax_id_mappings must FORCE row level security/, preflight: false)
    end

    it "accepts Oregon settings with a legacy bucket in another region, without connecting to anything" do
      expect(PG).not_to receive(:connect)
      expect(Aws::S3::Client).not_to receive(:new)
      expect { described_class.preflight!(env) }.not_to raise_error
      expect { described_class.preflight!(env.merge("TAX_QUARANTINE_BUCKET" => "tax-quarantine-rehearsal-usw2")) }.not_to raise_error
      ready_firm!
      expect { described_class.ready!(organization: organization, operator: operator, env: env) }.not_to raise_error
    end
  end

  it "rehearses both passes, the backfill, the portal dry run and the native readers, and reports counts only" do
    snapshot = TaxMigrationFixture.build(large_documents: false, **bound_staff)
    seed_work_hours!
    client_portal_on!
    enforce_as_runtime_role!
    allow(StagingMailTransport).to receive(:deliver)
    audit_before = tax_system { TaxAuditLog.where(organization_id: organization.id).where.not(event_category: "system_scope").count }

    # The native reader check is an audited read: it appends Tax system
    # scope audit entries and changes no business row.
    native_check = {}
    allow_any_instance_of(described_class).to receive(:native_readers).and_wrap_original do |method|
      state = business_state
      entries = audit_entries
      result = method.call
      native_check[:unchanged] = business_state == state
      native_check[:audit] = (audit_entries - entries).map(&:last)
      result
    end
    expect(TaxDocumentStorage).to receive(:new).with(env: env).and_call_original

    report = nil
    expect { report = rehearsal(snapshot, verify_native_readers: true).run! }.not_to have_enqueued_job(ScanTaxReturnDocumentJob)

    expect(report).to be_ok
    result = report.to_h
    expect(result).to include("mode" => "isolated_oregon", "organization_id" => organization.id, "ok" => true)
    expect(result["steps"].keys).to eq(steps)
    expect(result["steps"].values).to all(include("ok" => true))
    expect(result["timings_ms"].keys).to eq(steps + %w[total])
    expect(result["timings_ms"].values).to all(be_a(Integer).and(be >= 0))
    expect(result["timings_ms"]["total"]).to eq(result["timings_ms"].values_at(*steps).sum)

    first, second = result["steps"].values_at("pass_1", "pass_2")
    expect(first["parity"]).to include("ok" => true, "documents" => { "source" => 6, "verified" => 6, "mismatched" => 0 })
    expect(first["bank"]).to eq("encrypted" => 2, "plaintext" => 2)
    expect(first["stats"]["clients"]).to eq("created" => 6, "updated" => 1, "unchanged" => 0, "skipped" => 0)
    expect(second).to include("ok" => true, "idempotent" => true, "parity" => first["parity"], "adjustments" => first["adjustments"])
    expect(second["stats"].values.map { |outcome| outcome.values_at("created", "updated") }).to all(eq([ 0, 0 ]))

    backfill = result["steps"]["payroll_backfill"]
    expect(backfill).to include("ok" => true, "updated" => 6)
    expect(backfill["tables"]["practice_operation_tasks"]).to include("updated" => 1, "conflicting" => 0)
    expect(backfill["tables"]["work_hour_rows"]).to include("updated" => 2, "terminated_or_unlinked_staff_rows" => 1)

    expect(result["steps"]["portal_onboarding_dry_run"]).to eq("ok" => true, "dry_run" => true,
      "counts" => { "ready" => 1, "staged" => 1 })

    expect(native_check[:unchanged]).to be(true)
    expect(native_check[:audit]).to be_present.and(all(eq("system_scope")))
    native = result["steps"]["native_readers"]
    expect(native).to include("ok" => true, "master_enabled" => false)
    expect(native["feed"]["clients"].values.sum).to eq(7)
    expect(native["feed"]["categories"].values.sum).to eq(3)
    expect(native["work_hour_rows"]).to eq("total" => 2, "client_rows_rerouted" => 0, "client_rows_unmatched" => 0,
      "staff_rows_rerouted" => 0, "staff_rows_unmatched" => 0)

    # A dry run: no email, no invitation and no campaign audit entry.
    expect(StagingMailTransport).not_to have_received(:deliver)
    tax_system do
      expect(TaxClientAccountLink.for_organization(organization).where.not(invite_token_digest: nil)).to be_empty
      expect(TaxAuditLog.where(organization_id: organization.id,
        action: [ TaxMigration::PortalOnboardingCampaign::ACTION, TaxMigration::PortalOnboardingCampaign::LINK_ACTION ])).to be_empty
      expect(TaxAuditLog.where(organization_id: organization.id).where.not(event_category: "system_scope").count).to be > audit_before
    end

    json = result.to_json
    secrets = TaxMigrationFixture::BANK_VALUES + [ TaxMigrationFixture::LEGACY_PRIMARY_KEY, TaxMigrationFixture::LEGACY_SALT,
      "example.test", "Example.test", "Taxpayer", "Preparer", "Placeholder", "Former Reviewer", "1980-04-02",
      "tax-snapshot.invalid", "snapshot-pass", "tax-documents-rehearsal-usw2", "legacy-tax-documents-snapshot", "demo-practice.example" ]
    secrets.each { |secret| expect(json).not_to include(secret) }
    expect(json).not_to match(/\d{9,}/)
  end

  it "reports a step that fails and runs none after it" do
    snapshot = TaxMigrationFixture.build(large_documents: false)
    ready_firm!
    allow_any_instance_of(TaxMigration::Runner).to receive(:run!)
      .and_raise(TaxMigration::RecordFailed, "documents legacy row 1 failed: invalid filename")
    expect(TaxMigration::PayrollCrosswalkBackfill).not_to receive(:new)
    expect(TaxMigration::PortalOnboardingCampaign).not_to receive(:new)

    report = rehearsal(snapshot, verify_native_readers: true).run!

    expect(report).not_to be_ok
    expect(report.to_h["steps"]).to eq("enum_audit" => audit_ok, "pass_1" => { "ok" => false, "error_class" => "TaxMigration::RecordFailed",
      "message" => "documents legacy row 1 failed: invalid filename" })
    expect(report.to_h["timings_ms"].keys).to eq(%w[enum_audit pass_1 total])

    # A message that could carry a value is withheld.
    allow_any_instance_of(TaxMigration::Runner).to receive(:run!)
      .and_raise(TaxMigration::RecordFailed, "documents legacy row 1 failed: taxpayer.one@example.test 954321877")
    expect(rehearsal(snapshot).run!.to_h.dig("steps", "pass_1", "message")).to eq("message withheld")
  end

  it "stops before pass 1 when the snapshot holds unmapped enum values, reporting every column as counts" do
    base = TaxMigrationFixture.build(large_documents: false)
    rows = TaxMigration::Source::TABLES.to_h { |table| [ table, base.source.rows(table) ] }
    unmapped = { "clients" => [ 1, "filing_status", "separated" ], "tax_returns" => [ 2, "payment_status", "comped" ],
                 "operation_tasks" => [ 1, "status", "waiting" ] }
    unmapped.each do |table, (id, column, value)|
      rows[table] = rows[table].map { |row| row["id"] == id ? row.merge(column => value) : row }
    end
    snapshot = TaxMigrationFixture::Snapshot.new(TaxMigration::MemorySource.new(rows), base.objects, base.decryptor)
    ready_firm!
    expect(TaxMigration::Runner).not_to receive(:new)
    state = business_state

    report = rehearsal(snapshot, verify_native_readers: true).run!

    expect(report).not_to be_ok
    expect(report.to_h["steps"]).to eq("enum_audit" => { "ok" => false, "columns_checked" => 36, "unmapped" => {
      "clients.filing_status" => { "affected_rows" => 1, "distinct_unrecognized_values" => 1 },
      "operation_tasks.status" => { "affected_rows" => 1, "distinct_unrecognized_values" => 1 },
      "tax_returns.payment_status" => { "affected_rows" => 1, "distinct_unrecognized_values" => 1 }
    } })
    expect(report.to_h["timings_ms"].keys).to eq(%w[enum_audit total])
    expect(business_state).to eq(state)
    expect(stored_files).to be_empty
    json = report.to_h.to_json
    [ "separated", "comped", "waiting" ].each { |value| expect(json).not_to include(value) }
  end

  it "withholds any message with a URL or a long or formatted number" do
    [ "failed for 123-45-6789", "EIN 12-3456789 rejected", "call (671) 555-0100", "routing 954 321 877",
      "account 5550001234567", "could not reach https://snapshot.invalid/tax", "postgres://reader@host/db" ].each do |message|
      expect(described_class.safe_message(TaxMigration::Error.new(message))).to eq("message withheld"), message
    end
    [ "documents legacy row 1 failed: invalid filename", "operation_template_tasks legacy row 5 failed: unmigrated template task 99",
      "TAX_STORAGE_REGION must be us-west-2" ].each do |message|
      expect(described_class.safe_message(TaxMigration::Error.new(message))).to eq(message)
    end
  end

  it "stops after pass 1 when its parity fails, before the backfill runs" do
    snapshot = TaxMigrationFixture.build(large_documents: false, **bound_staff)
    seed_work_hours!
    client_portal_on!
    allow_any_instance_of(TaxMigration::Parity).to receive(:call).and_wrap_original do |method|
      result = method.call
      result.with(documents: result.documents.merge("mismatched" => 1))
    end
    expect(TaxMigration::PayrollCrosswalkBackfill).not_to receive(:new)
    expect(TaxMigration::PortalOnboardingCampaign).not_to receive(:new)

    report = rehearsal(snapshot, verify_native_readers: true).run!

    expect(report).not_to be_ok
    expect(report.to_h["steps"].keys).to eq(%w[enum_audit pass_1])
    expect(report.to_h.dig("steps", "pass_1")).to include("ok" => false)
    expect(report.to_h.dig("steps", "pass_1", "parity", "documents")).to include("mismatched" => 1)
    expect(report.to_h["timings_ms"].keys).to eq(%w[enum_audit pass_1 total])
  end

  it "stops after pass 2 when it isn't idempotent, before the backfill runs" do
    snapshot = TaxMigrationFixture.build(large_documents: false, **bound_staff)
    seed_work_hours!
    client_portal_on!
    runs = 0
    allow_any_instance_of(TaxMigration::Runner).to receive(:run!).and_wrap_original do |method|
      report = method.call
      (runs += 1) == 2 ? report.with(adjustments: report.adjustments.merge("dependent_name_filled" => 2)) : report
    end
    expect(TaxMigration::PayrollCrosswalkBackfill).not_to receive(:new)

    report = rehearsal(snapshot).run!

    expect(report).not_to be_ok
    expect(report.to_h["steps"].keys).to eq(%w[enum_audit pass_1 pass_2])
    expect(report.to_h.dig("steps", "pass_1", "ok")).to be(true)
    expect(report.to_h.dig("steps", "pass_2")).to include("ok" => false, "idempotent" => false)
  end

  it "passes a second pass that doesn't repeat pass 1's workflow stage slug disambiguation" do
    TenantScope.as_tax_system(reason: "Rename a default stage for the spec", actor: "spec") do
      TaxWorkflowStage.create!(organization: organization, slug: "closed", name: "Closed", platform_default_key: "complete",
        requires_signature_before_entry: true, is_terminal: true, position: 90)
    end
    base = TaxMigrationFixture.build(large_documents: false, **bound_staff)
    rows = TaxMigration::Source::TABLES.to_h { |table| [ table, base.source.rows(table) ] }
    rows["workflow_stages"] += [ { "id" => 9, "slug" => "closed", "name" => "Closed (legacy)", "description" => nil,
      "color" => nil, "position" => 9, "is_active" => true, "notify_client" => false, **TaxMigrationFixture.stamps(-100) } ]
    snapshot = TaxMigrationFixture::Snapshot.new(TaxMigration::MemorySource.new(rows), base.objects, base.decryptor)
    seed_work_hours!
    client_portal_on!

    report = rehearsal(snapshot).run!

    expect(report).to be_ok
    first, second = report.to_h["steps"].values_at("pass_1", "pass_2")
    expect(first["adjustments"]).to include("workflow_stage_slug_disambiguated" => 1)
    expect(second["adjustments"]).not_to include("workflow_stage_slug_disambiguated")
    expect(second).to include("ok" => true, "idempotent" => true)
  end
end
