# frozen_string_literal: true

require "rails_helper"

# p4.07 (#999): Staff Time History (#841) for the isolated Oregon rehearsal.
# Every guard refuses before the snapshot is read; the export is built in
# memory as cornerstone-tax's exporter builds it, imported into the live
# practice company, and the rehearsal's payroll backfill then maps every
# migrated hour row to a native entry. Reports hold counts only.
RSpec.describe TaxMigration::RehearsalTimeHistoryImport, :rls do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let(:phone_clock) { Timekeeping::PhoneClock::SWITCH_KEY }
  let!(:organization) { create(:organization) }
  let!(:company) { create(:company, organization: organization, payroll_environment: "live") }
  let!(:operator) { create(:user, organization: organization, company: company, role: :org_admin) }
  let(:storage_root) { Pathname(Dir.mktmpdir("tax-rehearsal-storage")) }
  let(:env) do
    { "DEPLOYMENT_ENV" => "rehearsal", "TAX_REHEARSAL_MODE" => "isolated_oregon", "PORTAL_EMAIL_NOTIFICATIONS_ENABLED" => "false",
      "TAX_DATABASE_REGION" => "aws-us-west-2", "TAX_STORAGE_REGION" => "us-west-2",
      "TAX_DOCUMENTS_BUCKET" => "tax-documents-rehearsal-usw2", "LEGACY_TAX_S3_BUCKET" => "legacy-tax-documents-snapshot",
      "LEGACY_TAX_S3_REGION" => "ap-southeast-2",
      "LEGACY_TAX_DATABASE_URL" => "postgresql://snapshot-reader:snapshot-pass@tax-snapshot.invalid:5432/tax_snapshot",
      "PRODUCTION_DATABASE_HOSTS" => "ep-production-000004.us-west-2.aws.neon.tech",
      "DATABASE_URL" => "postgresql://payroll@ep-rehearsal-000003.us-west-2.aws.neon.tech/payroll_rehearsal" }
  end
  let(:process_env) { ENV.to_h.except(*env.keys, "RLS_DATABASE_URL", "MIGRATION_DATABASE_URL") }
  let(:correction) { TaxMigrationTimeHistoryFixture::CORRECTION }

  before do
    stub_const("TaxDocumentStorage::LOCAL_ROOT", storage_root)
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    RlsDatabase.reset_isolated_runtime_cache!
    with_env(env)
  end

  after do
    FileUtils.rm_rf(storage_root)
    RlsDatabase.reset_isolated_runtime_cache!
  end

  # ModuleSwitch reads the process's settings, so the specs set them too.
  def with_env(values)
    stub_const("ENV", process_env.merge(values.compact))
  end

  def tax_system(&)
    TenantScope.as_tax_system(reason: "Inspect the rehearsal", actor: "spec", &)
  end

  def importer(source, env: self.env, **options)
    described_class.new(organization: organization, operator: operator, source: source, env: env, **options)
  end

  # The practice company, its recorded wording approval and Phone clock on
  # through its go-live gates (ModuleSwitch.turn_on!).
  def practice_company!(phone_clock_on: true)
    TenantScope.as_system(reason: "Designate the practice company for the spec") do
      setting = ClientProfitabilitySetting.for(organization)
      setting.practice_company = company
      setting.save!
    end
    return unless phone_clock_on

    TenantScope.with_company(company.id) do
      Timekeeping::PolicySettings.record_wording_approval!(company: company, actor: operator, note: "Client approved the wording",
        expected_version: Timekeeping::PolicySettings.for(company).version)
      ModuleSwitch.turn_on!(company, phone_clock, actor: operator, expected_id: nil,
        checks: ModuleSwitch::CHECKS.fetch(phone_clock).transform_values { "Verified fixture" },
        session_claims: { "sub" => "user_operator", "iat" => Time.current.to_i, "fva" => [ 0, 0 ], "two_factor_enabled" => true })
    end
  end

  # The operator's Tax admin grant and the client portal, which the
  # rehearsal's migration needs.
  def ready_firm!
    TenantScope.as_system(reason: "Grant Tax admin access for the spec") do
      TaxStaffAccessGrant.create!(organization: organization, user: operator, tax_role: "admin", status: "active",
        granted_at: Time.current)
      OrganizationModuleSwitch.create!(organization: organization, key: OrganizationModuleSwitch::TAX_PRACTICE_CLIENT_PORTAL_KEY,
        turned_on_at: Time.current)
    end
  end

  # Grant-linked Payroll logins for legacy staff 1-3 and 6; the operator is
  # legacy admin 1.
  def bound_staff
    logins = { admin: operator, employee: nil, placeholder: nil, stale: nil }.to_h do |key, user|
      user ||= create(:user, organization: organization, company: nil, role: :tax_only)
      grant = if key == :admin
        TaxStaffAccessGrant.lookup_active(user_id: user.id, organization_id: organization.id)
      else
        TenantScope.as_system(reason: "Grant Tax staff access for the spec") do
          TaxStaffAccessGrant.create!(organization: organization, user: user, tax_role: "employee", status: "active",
            granted_at: Time.current)
        end
      end
      [ key, [ user.id, grant.id ] ]
    end
    { payroll_user_ids: logins.transform_values(&:first), payroll_grant_ids: logins.transform_values(&:last) }
  end

  def snapshot_with_time(base = TaxMigrationFixture.build(large_documents: false))
    TaxMigrationTimeHistoryFixture.build(base)
  end

  # Payroll hours imported under legacy IDs, pointing at legacy entries 1 and 2.
  def seed_work_hours!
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

  describe "guards" do
    let(:source) { snapshot_with_time.source }

    before { practice_company! }

    def refuses(message, organization: self.organization, operator: self.operator, company: nil, **changes)
      changed = env.merge(changes.transform_keys(&:to_s)).compact
      expect(source).not_to receive(:rows)
      expect(source).not_to receive(:find)
      expect(source).not_to receive(:table?)
      expect(Timekeeping::StaffTimeHistory::Importer).not_to receive(:new)
      expect do
        described_class.new(organization: organization, operator: operator, source: source, company: company, env: changed).run!
      end.to raise_error(TaxMigration::Refused, message)
      expect { described_class.ready!(organization: organization, operator: operator, company: company, env: changed) }
        .to raise_error(TaxMigration::Refused, message)
    end

    it "refuses outside the isolated Oregon rehearsal" do
      [ nil, "production", "staging", "local" ].each do |deployment|
        refuses(/DEPLOYMENT_ENV must be rehearsal/, DEPLOYMENT_ENV: deployment)
      end
      [ nil, "", "isolated", "ISOLATED_OREGON" ].each do |mode|
        refuses(/TAX_REHEARSAL_MODE must be isolated_oregon/, TAX_REHEARSAL_MODE: mode)
      end
      refuses(/TAX_STORAGE_REGION must be us-west-2/, TAX_STORAGE_REGION: "ap-southeast-2")
      refuses(/direct \(unpooled\) endpoint/, LEGACY_TAX_DATABASE_URL: "postgresql://reader@tax-snapshot.invalid:6543/tax_snapshot")
    end

    it "refuses without PRODUCTION_DATABASE_HOSTS or with a Payroll database on it" do
      refuses(/needs PRODUCTION_DATABASE_HOSTS set/, PRODUCTION_DATABASE_HOSTS: nil)
      refuses(/needs PRODUCTION_DATABASE_HOSTS set/, PRODUCTION_DATABASE_HOSTS: " ")
      refuses(/needs PRODUCTION_DATABASE_HOSTS set/,
        DATABASE_URL: "postgresql://payroll@ep-production-000004-pooler.us-west-2.aws.neon.tech/payroll")
      refuses(/needs PRODUCTION_DATABASE_HOSTS set/,
        MIGRATION_DATABASE_URL: "postgresql://owner@ep-production-000004.us-west-2.aws.neon.tech/payroll")
    end

    it "refuses a demo or inactive organization and an operator who isn't active firm staff" do
      refuses(/demo organization/, organization: create(:organization, demo: true))
      organization.update_columns(status: "inactive")
      refuses(/active destination organization/)
      organization.update_columns(status: "active")

      operator.update_columns(active: false)
      refuses(/active firm staff operator/)
      operator.update_columns(active: true)
      refuses(/active firm staff operator/, operator: create(:user, organization: organization, company: company, role: :employee))
      # Firm staff who can't administer the client's payroll.
      refuses(/can't administer the practice company/, operator: create(:user, organization: organization, company: nil, role: :tax_only))
      refuses(/can't administer the practice company/, operator: create(:user, organization: organization, company: create(:company, organization: organization), role: :accountant))
    end

    it "refuses without a live practice company, another company, or Phone clock off" do
      other = create(:company, organization: organization, payroll_environment: "live")
      refuses(/COMPANY_ID must be the organization's practice company/, company: other)
      expect { described_class.ready!(organization: organization, operator: operator, company: company, env: env) }.not_to raise_error

      activation = TenantScope.with_company(company.id) { CompanyModuleSwitch.open.find_by!(company_id: company.id, key: phone_clock) }
      TenantScope.with_company(company.id) do
        ModuleSwitch.turn_off!(company, phone_clock, actor: operator, expected_id: activation.id, reason: "Rehearsal reset")
      end
      refuses(/Turn on Phone clock for the practice company first/)

      TenantScope.as_system(reason: "Clear the practice company for the spec") do
        ClientProfitabilitySetting.for(organization).update_columns(practice_company_id: nil)
      end
      refuses(/no live practice company/)
    end

    it "refuses with the RLS guard off or an isolated Tax runtime that doesn't verify" do
      allow(RlsContextGuard).to receive(:mode).and_return("off")
      refuses(/RLS context guard on/)
      allow(RlsContextGuard).to receive(:mode).and_return("raise")

      allow(RlsDatabase).to receive(:verify_isolated_runtime!)
        .and_raise(RlsDatabase::IsolatedRuntimeNotReadyError, "legacy_tax_id_mappings must FORCE row level security")
      refuses(/legacy_tax_id_mappings must FORCE row level security/)
    end
  end

  describe "the export" do
    it "matches cornerstone-tax's Staff Time History v1 manifest and chunks, in memory" do
      expect(File).not_to receive(:write)
      generated_at = Time.utc(2026, 12, 7, 0, 0, 0)
      export = importer(snapshot_with_time.source, generated_at: generated_at).build
      manifest = export.fetch("manifest")
      chunks = export.fetch("chunks")

      expect(manifest).to include("schema_version" => "1.0", "source" => "cornerstone_tax", "generated_at" => "2026-12-07T00:00:00Z",
        "chunk_count" => 1, "chunk_checksums" => [ Timekeeping::StaffTimeHistory.checksum(chunks.first) ])
      expect(manifest["range"]).to eq("start" => "2026-01-10", "end" => "2026-12-07")
      expect(manifest["export_id"]).to match(/\Atax-sth-20261207T000000Z-[0-9a-f]{12}\z/)
      expect(manifest["expected"]).to eq("entries" => 2, "allocations" => 2, "exports" => 1, "practice_references" => 2,
        "recorded_minutes" => 225, "by_approval_status" => { "approved" => 1, "pending" => 1, "denied" => 0, "none" => 0 })
      expect(manifest["users"]).to eq([ { "id" => 2, "role" => "employee", "email" => "preparer.bravo@example.test" },
                                        { "id" => 4, "role" => "employee", "email" => "former.reviewer@example.test" } ])

      chunk = chunks.first
      expect(chunk.keys).to eq(%w[export_id index entries exports practice_references])
      expect(chunk).to include("export_id" => manifest["export_id"], "index" => 0)
      clock, manual = chunk["entries"]
      expect(clock).to eq("id" => 1, "work_version" => 1, "user_id" => 2, "work_date" => "2026-01-10",
        "clock_in_at" => "2026-01-09T22:00:00Z", "clock_out_at" => "2026-01-09T23:30:00Z", "start_time" => "08:00",
        "end_time" => "09:30", "hours" => 1.5, "break_minutes" => 0, "entry_method" => "clock", "status" => "completed",
        "approval_status" => "approved", "overtime_status" => nil, "client_id" => 3, "category_id" => 2, "task_id" => 3,
        "tax_return_id" => 3, "period_type" => nil, "period_start" => nil, "locked_at" => nil,
        "updated_at" => TaxMigrationFixture.at(-15, 1).iso8601, "allocations" => [])
      expect(manual).to include("start_time" => nil, "end_time" => nil, "hours" => 2.25, "period_start" => "2026-01-01",
        "correction" => { "reason" => correction, "authorized_by" => "preparer.alpha@example.test",
                          "authorized_at" => TaxMigrationFixture.at(-12).iso8601 })
      expect(manual["allocations"]).to eq([
        { "id" => 11, "position" => 0, "hours" => 1, "client_id" => 3, "category_id" => 2, "task_id" => 3, "period_type" => nil,
          "period_start" => nil },
        { "id" => 12, "position" => 1, "hours" => 1.25, "client_id" => 1, "category_id" => 2, "task_id" => nil, "period_type" => nil,
          "period_start" => nil }
      ])
      expect(chunk["exports"]).to eq([ { "public_id" => "rex_p407_0001", "export_type" => "payroll_hours_pdf", "checksum" => "b" * 64,
        "state" => "active", "readiness_status" => "complete", "protects_entries" => true, "start_date" => "2026-01-01",
        "end_date" => "2026-01-15", "generated_at" => TaxMigrationFixture.at(-13).iso8601, "stale_at" => nil, "stale_reason" => nil,
        "entry_ids" => [ 1, 2 ], "summary" => { "total_hours" => 3.75 } } ])
      expect(chunk["practice_references"]).to eq([
        { "kind" => "operation_task", "id" => 1, "entry_id" => 1, "client_id" => 3, "label" => "Reconcile bank", "status" => "done" },
        { "kind" => "tax_return", "id" => 3, "entry_id" => 1, "label" => "2025 business return · Fixture Business Co",
          "status" => "not_filed" }
      ])
    end

    it "stamps the export with the snapshot's newest change, so the same snapshot always gives the same export" do
      source = snapshot_with_time.source
      export = importer(source).build
      expect(export).to eq(importer(source).build)
      expect(export.dig("manifest", "generated_at")).to eq(TaxMigrationFixture.at(-15, 1).iso8601)
      expect(export.dig("manifest", "range")).to eq("start" => "2026-01-10", "end" => "2026-01-11")
      expect(export.dig("manifest", "export_id")).to start_with("tax-sth-#{TaxMigrationFixture.at(-15, 1).strftime('%Y%m%dT%H%M%SZ')}-")

      empty = TaxMigration::MemorySource.new(TaxMigration::Source::TABLES.index_with { [] })
      empty_export = importer(empty).build
      expect(empty_export).to eq(importer(empty).build)
      expect(empty_export.dig("manifest", "generated_at")).to eq("2000-01-01T00:00:00Z")
    end

    it "refuses a snapshot without a table it reads, and takes an empty one" do
      base = snapshot_with_time.source
      rows = TaxMigration::Source::TABLES.to_h { |table| [ table, base.rows(table) ] }
      expect { importer(TaxMigration::MemorySource.new(rows.except("time_entry_breaks", "report_exports"))).build }
        .to raise_error(TaxMigration::SourceError, "The cornerstone-tax snapshot has no time_entry_breaks, report_exports table")
      export = importer(TaxMigration::MemorySource.new(rows.merge("time_entry_breaks" => [], "report_exports" => []))).build
      expect(export.dig("manifest", "expected")).to include("entries" => 2, "exports" => 0)
    end

    it "puts more saved exports than one chunk holds in export-only chunks ahead of every entry they protect" do
      practice_company!
      base = snapshot_with_time.source
      rows = TaxMigration::Source::TABLES.to_h { |table| [ table, base.rows(table) ] }
      template = rows["report_exports"].first
      rows["report_exports"] += (3..502).map do |id|
        template.merge("id" => id, "public_id" => format("rex_p407_%04d", id), "checksum" => format("%064x", id),
          "entry_ids" => id == 502 ? [ 1 ] : [])
      end
      source = TaxMigration::MemorySource.new(rows)

      chunks = importer(source).build.fetch("chunks")

      expect(chunks.map { |chunk| [ chunk["exports"].length, chunk["entries"].map { |entry| entry["id"] } ] })
        .to eq([ [ 500, [] ], [ 1, [] ], [ 0, [ 1, 2 ] ] ])
      protecting = chunks.index { |chunk| chunk["exports"].any? { |export| export["entry_ids"] == [ 1 ] } }
      covered = chunks.index { |chunk| chunk["entries"].any? { |entry| entry["id"] == 1 } }
      expect(protecting).to be < covered
      expect(chunks.map { |chunk| chunk["index"] }).to eq([ 0, 1, 2 ])

      report = importer(source).run!
      expect(report.to_h).to include("ok" => true, "chunk_count" => 3, "chunks_applied" => 3)
      expect(report.to_h["imported"]).to include("exports" => 501, "entries" => 2)
    end

    it "splits chunks at the entry limit and refuses a negative break" do
      export = importer(snapshot_with_time.source, limits: { entries: 1 }).build
      expect(export.dig("manifest", "chunk_count")).to eq(2)
      expect(export["chunks"].map { |chunk| chunk["entries"].map { |entry| entry["id"] } }).to eq([ [ 1 ], [ 2 ] ])
      expect(export["chunks"].map { |chunk| chunk["exports"].length }).to eq([ 1, 0 ])
      expect(export.dig("manifest", "chunk_checksums")).to eq(export["chunks"].map { |chunk| Timekeeping::StaffTimeHistory.checksum(chunk) })

      base = snapshot_with_time.source
      rows = TaxMigration::Source::TABLES.to_h { |table| [ table, base.rows(table) ] }
      rows["time_entries"] = rows["time_entries"].map { |entry| entry["id"] == 2 ? entry.merge("break_minutes" => -5) : entry }
      expect { importer(TaxMigration::MemorySource.new(rows)).build }
        .to raise_error(TaxMigration::RecordFailed, /time entry 2 has a negative break/)
    end
  end

  it "imports the history into the live practice company, and the rehearsal then maps every hour row to a native entry" do
    ready_firm!
    snapshot = snapshot_with_time(TaxMigrationFixture.build(large_documents: false, **bound_staff))
    practice_company!
    seed_work_hours!
    enforce_as_runtime_role!
    expect(File).not_to receive(:write)
    expect(Net::HTTP).not_to receive(:start)

    generated_at = Time.utc(2026, 12, 7)
    report = importer(snapshot.source, generated_at: generated_at).run!

    expect(report).to be_ok
    result = report.to_h
    import = TenantScope.with_company(company.id) { TimekeepingHistoryImport.find(result["import_id"]) }
    expect(result).to include("mode" => "isolated_oregon", "organization_id" => organization.id, "company_id" => company.id,
      "ok" => true, "status" => "completed", "chunk_count" => 1, "chunks_applied" => 1, "entries_exported" => 2)
    expect(result["exported"]).to include("entries" => 2, "allocations" => 2, "exports" => 1, "practice_references" => 2,
      "recorded_minutes" => 225)
    expect(result["imported"]).to include("entries" => 2, "new_entries" => 2, "allocations" => 2, "exports" => 1,
      "practice_references" => 2, "recorded_minutes" => 225)
    expect(result["reconciliation"]["totals"]).to include("entries" => 2, "revisions" => 2, "held_revisions" => 0)
    expect(result["timings_ms"].keys).to eq(%w[export import total])
    expect(import).to have_attributes(company_id: company.id, status: "completed", started_by_user_id: operator.id)

    # Run again, the same export resumes its import and applies nothing; a
    # new export of the same snapshot stages nothing new.
    resumed = importer(snapshot.source, generated_at: generated_at).run!
    expect(resumed.to_h).to include("ok" => true, "import_id" => import.id, "chunks_applied" => 0)
    again = importer(snapshot.source, generated_at: generated_at + 1.hour).run!
    expect(again.to_h).to include("ok" => true, "chunks_applied" => 1)
    expect(again.import_id).not_to eq(import.id)
    expect(again.to_h["imported"]).to include("unchanged_revisions" => 2, "unchanged_exports" => 1)
    expect(again.to_h["imported"]).not_to include("new_entries")

    rehearsal = TaxMigration::RehearsalRunner.new(organization: organization, operator: operator, source: snapshot.source,
      objects: snapshot.objects, bank_decryptor: snapshot.decryptor, env: env).run!

    expect(rehearsal).to be_ok
    backfill = rehearsal.to_h.dig("steps", "payroll_backfill")
    expect(backfill["tables"]["work_hour_rows"]).to include("conflicting" => 0)
    expect(backfill["tables"]["work_hour_rows"]["unmapped"]).to include("native_entry_ids" => 0)
    expect(backfill["tables"]["practice_operation_tasks"]).to include("updated" => 1, "conflicting" => 0)
    native = TenantScope.with_company(company.id) do
      Timekeeping::StaffTimeHistory.current_revisions(company).pluck(:source_entry_id, :id).to_h
    end
    rows = TenantScope.as_system(reason: "Inspect the rehearsal") do
      WorkHourRow.where(organization_id: organization.id).order(:id).pluck(:entry_ids, :native_entry_ids)
    end
    expect(rows).to eq([ [ [ 1 ], [ native.fetch(1) ] ], [ [ 2 ], [ native.fetch(2) ] ] ])

    json = [ result, resumed.to_h, again.to_h, rehearsal.to_h ].to_json
    secrets = [ "example.test", "Example.test", "Preparer", "Former", "Reviewer", "Taxpayer", "Fixture Business Co",
      "Reconcile bank", correction, "Bank reconciliation", "Second line", "rex_p407", "tax-sth-", "tax-snapshot.invalid",
      "snapshot-pass", "neon.tech", "http" ]
    secrets.each { |secret| expect(json).not_to include(secret) }
  end

  it "reports review states other than Tax's own as unknown, never by the snapshot's text" do
    practice_company!
    marker = "pending.reviewer@example.test"
    base = snapshot_with_time.source
    rows = TaxMigration::Source::TABLES.to_h { |table| [ table, base.rows(table) ] }
    rows["time_entries"] = rows["time_entries"].map { |entry| entry["id"] == 2 ? entry.merge("approval_status" => marker) : entry }

    report = importer(TaxMigration::MemorySource.new(rows)).run!

    expect(report).to be_ok
    result = report.to_h
    expect(result.dig("exported", "by_approval_status")).to eq("approved" => 1, "pending" => 0, "denied" => 0, "none" => 0, "unknown" => 1)
    expect(result.dig("imported", "by_approval_status")).to eq("approved" => 1, "unknown" => 1)
    expect(result.to_json).not_to include(marker)
    expect(result.to_json).not_to include("example.test")
  end

  it "resumes an import that stopped part way when run again over the same snapshot" do
    practice_company!
    source = snapshot_with_time.source
    failed = false
    allow_any_instance_of(Timekeeping::StaffTimeHistory::ChunkWriter).to receive(:entry!).and_wrap_original do |method, row|
      if row["id"] == 2 && !failed
        failed = true
        raise ActiveRecord::StatementInvalid, "PG::Error: row 2 for preparer.alpha@example.test"
      end
      method.call(row)
    end

    expect { importer(source, limits: { entries: 1 }).run! }.to raise_error(ActiveRecord::StatementInvalid)
    stopped = TenantScope.with_company(company.id) { TimekeepingHistoryImport.sole }
    expect(stopped).to have_attributes(status: "in_progress", next_chunk: 1, chunk_count: 2, failed_attempts: 1)

    report = importer(source, limits: { entries: 1 }).run!

    expect(report.to_h).to include("ok" => true, "import_id" => stopped.id, "status" => "completed", "chunk_count" => 2,
      "chunks_applied" => 1)
    expect(report.to_h["imported"]).to include("entries" => 2, "new_entries" => 2)
    expect(TenantScope.with_company(company.id) { TimekeepingHistoryImport.count }).to eq(1)
  end

  it "reports a refused chunk by its code only" do
    ready_firm!
    practice_company!
    snapshot = snapshot_with_time
    allow_any_instance_of(Timekeeping::StaffTimeHistory::Importer).to receive(:start!)
      .and_raise(Timekeeping::StaffTimeHistory::ConflictError.new("import_in_progress", "Export tax-sth-x for preparer.alpha@example.test"))

    expect { importer(snapshot.source).run! }
      .to raise_error(TaxMigration::RecordFailed, "Staff time history import refused (import_in_progress)")
  end
end
