# frozen_string_literal: true

require "rails_helper"

# p4.04 (#996): Payroll's native Tax ID columns filled from the crosswalk and
# the Staff Time History import, under the real non-owner payroll_app role.
RSpec.describe TaxMigration::PayrollCrosswalkBackfill, :rls do
  include EnforcedRlsHelpers
  include PracticeChoicesHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:organization) { create(:organization) }
  let!(:operator) { create(:user, organization: organization, company: nil, role: :tax_only) }
  let(:import) do
    WorkHourImport.create!(organization: organization, status: "succeeded", trigger: "manual", range_start: Date.new(2026, 1, 1),
      range_end: Date.new(2026, 1, 31))
  end

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    RlsDatabase.reset_isolated_runtime_cache!
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  def backfill(organization: self.organization, operator: self.operator)
    described_class.new(organization: organization, operator: operator).run!
  end

  def tax_system(&)
    TenantScope.as_tax_system(reason: "Inspect the crosswalk backfill", actor: "spec", &)
  end

  def system(&)
    TenantScope.as_system(reason: "Inspect the crosswalk backfill", &)
  end

  def crosswalk!(entity_type, mapping)
    tax_system do
      mapping.each do |legacy_id, native_id|
        LegacyTaxIdMapping.create!(organization: organization, entity_type: entity_type, legacy_id: legacy_id, native_id: native_id)
      end
    end
  end

  def client_link!(tax_client_id, **values)
    WorkHourClientLink.create!(organization: organization, tax_client_id: tax_client_id, disposition: "internal",
      tax_client_name: "Legacy client #{tax_client_id}", **values)
  end

  def staff_link!(tax_user_id)
    WorkHourStaffLink.create!(organization: organization, tax_user_id: tax_user_id, disposition: "no_payroll",
      email: "legacy#{tax_user_id}@example.test")
  end

  def hour_row!(tax_user_id, tax_client_id, category_id: nil, task_id: nil, entry_ids: [], **values)
    WorkHourRow.create!(organization: organization, work_hour_import: import, tax_user_id: tax_user_id, tax_client_id: tax_client_id,
      category_id: category_id, task_id: task_id, client_name: "Legacy client #{tax_client_id}", approval_state: "approved",
      hours: 1.5, work_date: Date.new(2026, 1, 10), entry_ids: entry_ids, **values)
  end

  def work_hours
    system do
      [ WorkHourClientLink, WorkHourStaffLink, WorkHourRow ].to_h do |model|
        [ model.table_name, model.where(organization_id: organization.id).order(:id).map(&:attributes) ]
      end
    end
  end

  def legacy_only(state)
    state.transform_values { |rows| rows.map { |row| row.reject { |column, _| column.start_with?("native_") } } }
  end

  # A day log in company as p2.03 stores it, with one line per [client,
  # category, task] Tax ID triple. Call it before enforce_as_runtime_role!.
  def day_log!(company, *lines)
    admin = create(:user, role: :org_admin, organization: company.organization, company: company)
    worker = system { create(:employee, company: company) }
    TenantScope.with_company(company.id) do
      subject = TimekeepingClockSubject.find_or_create_by!(company: company, employee: worker)
      log = TimekeepingWorkLog.create!(company: company, clock_subject: subject, employee: worker, kind: "day_log",
        work_date: Date.new(2026, 3, 2), created_by_user: admin, total_minutes: 30 * lines.size, review_status: "pending")
      revision = TimekeepingWorkLogRevision.create!(company: company, work_log: log, revision_number: 1, author_user: admin,
        author_kind: "worker", total_minutes: 30 * lines.size, action_key: "log-#{SecureRandom.hex(6)}",
        request_fingerprint: SecureRandom.hex(32))
      lines.each.with_index(1).map do |(client_id, category_id, task_id), position|
        client, category, task = { "client" => client_id, "category" => category_id, "task" => task_id }
          .map { |kind, source_id| source_id && practice_choice(company, kind, source_id) }
        TimekeepingWorkLine.create!(company: company, work_log: log, revision: revision, position: position, minutes: 30,
          work_date: log.work_date, client_choice: client, client_name_snapshot: client.name, client_source_id: client.source_id,
          internal_client: client.internal, catalog_revision: "rev-1", category_choice: category,
          category_name_snapshot: category&.name, category_source_id: category&.source_id, task_choice: task,
          task_name_snapshot: task&.name, task_source_id: task&.source_id)
      end
    end
  end

  def refuses(sql, message)
    expect { ActiveRecord::Base.transaction(requires_new: true) { connection.execute(sql) } }
      .to raise_error(ActiveRecord::StatementInvalid, message)
  end

  def counts(updated: 0, unchanged: 0, conflicting: 0, unmapped: {}, **extra)
    { "updated" => updated, "unchanged" => unchanged, "conflicting" => conflicting, "unmapped" => unmapped, **extra.transform_keys(&:to_s) }
  end

  describe "work_hour_*" do
    let!(:staff_user) { create(:user, organization: organization, company: nil, role: :tax_only) }
    let!(:grant) do
      system do
        TaxStaffAccessGrant.create!(organization: organization, user: staff_user, tax_role: "employee", status: "active",
          granted_at: Time.current, tax_user_id: 4)
      end
    end

    before do
      # Legacy and native IDs overlap and swap: legacy client 1 is native 2
      # and legacy 2 is native 1, so an in-place rewrite would collide.
      crosswalk!("tax_client", 1 => 2, 2 => 1)
      crosswalk!("practice_service_type", 2 => 1, 1 => 2)
      crosswalk!("practice_service_task", 3 => 2, 2 => 3)
      # Legacy staff 2 is grant-linked; legacy staff 4 was terminated and
      # never bound, so the crosswalk has no tax_user entry for them.
      crosswalk!("tax_user", 2 => staff_user.id)
      enforce_as_runtime_role!
    end

    it "fills the native columns beside unchanged legacy IDs, keeping terminated staff on their legacy ID, and changes nothing on a rerun" do
      links = system { [ client_link!(1), client_link!(2) ] }
      staff = system { [ staff_link!(2), staff_link!(4) ] }
      rows = system do
        [ hour_row!(2, 1, category_id: 2, task_id: 3), hour_row!(4, 2, category_id: 1, task_id: 2),
          hour_row!(2, nil, unassigned: true, client_name: "Unassigned") ]
      end
      before = work_hours

      report = backfill
      expect(report).to be_ok
      expect(report.tables.slice("work_hour_client_links", "work_hour_rows", "work_hour_staff_links")).to eq(
        "work_hour_client_links" => counts(updated: 2, unmapped: { "native_tax_client_id" => 0 }),
        "work_hour_rows" => counts(updated: 3, terminated_or_unlinked_staff_rows: 1,
          unmapped: { "native_tax_client_id" => 0, "native_category_id" => 0, "native_task_id" => 0, "native_entry_ids" => 0 }),
        "work_hour_staff_links" => counts(updated: 1, unchanged: 1, terminated_or_unlinked_staff_rows: 1, unmapped: {})
      )

      after = work_hours
      expect(legacy_only(after)).to eq(legacy_only(before))
      system do
        expect(links.map { |link| link.reload.slice(:tax_client_id, :native_tax_client_id).values }).to eq([ [ 1, 2 ], [ 2, 1 ] ])
        expect(staff.map { |link| link.reload.slice(:tax_user_id, :native_user_id).values }).to eq([ [ 2, staff_user.id ], [ 4, nil ] ])
        expect(rows.map { |row| row.reload.slice(:tax_user_id, :native_user_id, :native_tax_client_id, :native_category_id, :native_task_id).values })
          .to eq([ [ 2, staff_user.id, 2, 1, 2 ], [ 4, nil, 1, 2, 3 ], [ 2, staff_user.id, nil, nil, nil ] ])
        expect(grant.reload.tax_user_id).to eq(4)
      end

      second = backfill
      expect(second.updated).to eq(0)
      expect(second.tables["work_hour_rows"]).to eq(report.tables["work_hour_rows"].merge("updated" => 0, "unchanged" => 3))
      expect(second.tables["work_hour_client_links"]).to include("updated" => 0, "unchanged" => 2)
      expect(second.tables["work_hour_staff_links"]).to include("updated" => 0, "unchanged" => 2, "terminated_or_unlinked_staff_rows" => 1)
      expect(work_hours).to eq(after)
    end

    it "counts a legacy ID with no crosswalk entry, and never overwrites a native ID that disagrees with the crosswalk" do
      link = system { client_link!(9) }
      row = system { hour_row!(2, 1, category_id: 2, native_tax_client_id: 7) }

      report = backfill
      expect(report).not_to be_ok
      expect(report.tables["work_hour_client_links"]).to eq(counts(unmapped: { "native_tax_client_id" => 1 }, unchanged: 1))
      expect(report.tables["work_hour_rows"]).to include("conflicting" => 1, "updated" => 0)
      system do
        expect(link.reload.native_tax_client_id).to be_nil
        expect(row.reload.slice(:native_tax_client_id, :native_category_id, :native_user_id).values).to eq([ 7, nil, nil ])
      end
    end
  end

  describe "native time entries and work lines" do
    let(:company) { demo_company_for(organization, "p404-practice") }
    let(:admin) { create(:user, role: :org_admin, organization: organization, company: company) }

    before { refresh_practice_choices!(company) }

    def in_company(&)
      TenantScope.with_company(company.id, &)
    end

    def native_ids(lines)
      in_company { lines.map { |line| line.reload.slice(:native_tax_client_id, :native_category_id, :native_task_id).values } }
    end

    it "records each work line's native IDs once and keeps every other column append-only" do
      crosswalk!("tax_client", 1 => 2, 2 => 1)
      crosswalk!("practice_service_type", 10 => 11, 11 => 10)
      crosswalk!("practice_service_task", 20 => 3)
      lines = day_log!(company, [ 2, 10, 20 ], [ 1, 11, nil ], [ 2, nil, nil ])
      enforce_as_runtime_role!

      report = backfill
      expect(report).to be_ok
      expect(report.tables["timekeeping_work_lines"]).to eq(
        counts(updated: 3, unmapped: { "native_tax_client_id" => 0, "native_category_id" => 0, "native_task_id" => 0 })
      )
      expect(native_ids(lines)).to eq([ [ 1, 11, 3 ], [ 2, 10, nil ], [ 1, nil, nil ] ])
      expect(backfill.tables["timekeeping_work_lines"]).to include("updated" => 0, "unchanged" => 3)

      line = lines.first
      unset = lines.last
      in_company do
        refuses("UPDATE timekeeping_work_lines SET minutes = 45 WHERE id = #{line.id}", /append-only/)
        refuses("UPDATE timekeeping_work_lines SET client_source_id = 1, native_tax_client_id = 2 WHERE id = #{line.id}", /append-only/)
        refuses("DELETE FROM timekeeping_work_lines WHERE id = #{line.id}", /append-only/)
        refuses("UPDATE timekeeping_work_lines SET native_tax_client_id = 5 WHERE id = #{line.id}", /Only the Payroll system scope/)
      end
      system do
        refuses("UPDATE timekeeping_work_lines SET native_tax_client_id = 5 WHERE id = #{line.id}", /native Tax ids once/)
        refuses("UPDATE timekeeping_work_lines SET native_task_id = NULL WHERE id = #{line.id}", /native Tax ids once/)
        refuses("UPDATE timekeeping_work_lines SET native_category_id = 4 WHERE id = #{unset.id}", /tk_work_lines_native_ids_check/)
      end
    end

    it "counts a work line whose Tax client has no crosswalk entry" do
      crosswalk!("tax_client", 1 => 2)
      lines = day_log!(company, [ 2, nil, nil ])
      enforce_as_runtime_role!

      report = backfill
      expect(report).not_to be_ok
      expect(report.tables["timekeeping_work_lines"]["unmapped"]).to include("native_tax_client_id" => 1)
      expect(native_ids(lines)).to eq([ [ nil, nil, nil ] ])
      # A company session can't pin an ID on its own evidence, even from NULL.
      in_company do
        refuses("UPDATE timekeeping_work_lines SET native_tax_client_id = 99 WHERE id = #{lines.first.id}", /Only the Payroll system scope/)
      end
      expect(native_ids(lines)).to eq([ [ nil, nil, nil ] ])
    end

    it "links work_hour_rows.native_entry_ids to each legacy entry's current revision, in order and once each" do
      export_id = "p404-history"
      manifest, chunks = history_export([ history_chunk(export_id, 0, entries: [ history_entry(1), history_entry(2) ]) ],
        export_id: export_id)
      import_history!(company, admin, manifest, chunks)
      # A later export carries entry 1's next revision.
      export_id = "p404-history-2"
      manifest, chunks = history_export([ history_chunk(export_id, 0, entries: [ history_entry(1, "work_version" => 1, "hours" => 3.0) ]) ],
        export_id: export_id)
      import_history!(company, admin, manifest, chunks)
      revisions = in_company do
        TimekeepingHistoryEntryRevision.where(company_id: company.id).order(:source_entry_id, :source_revision)
          .pluck(:source_entry_id, :source_revision, :id)
      end
      expect(revisions.map { |entry, revision, _| [ entry, revision ] }).to eq([ [ 1, 0 ], [ 1, 1 ], [ 2, 0 ] ])
      latest = revisions.to_h { |entry, _, id| [ entry, id ] }

      rows = system { [ hour_row!(501, nil, entry_ids: [ 2, 1, 2 ]), hour_row!(501, nil, entry_ids: [ 1, 404 ]) ] }
      enforce_as_runtime_role!

      report = backfill
      expect(report.tables["work_hour_rows"]).to include("updated" => 1, "unchanged" => 1, "terminated_or_unlinked_staff_rows" => 2)
      expect(report.tables["work_hour_rows"]["unmapped"]).to include("native_entry_ids" => 1)
      system do
        expect(rows.map { |row| row.reload.slice(:entry_ids, :native_entry_ids).values })
          .to eq([ [ [ 2, 1, 2 ], [ latest[2], latest[1] ] ], [ [ 1, 404 ], [] ] ])
      end
    end

    it "maps a legacy entry recorded in two of the organization's companies to nothing" do
      export_id = "p404-first"
      manifest, chunks = history_export([ history_chunk(export_id, 0, entries: [ history_entry(1), history_entry(2) ]) ],
        export_id: export_id)
      import_history!(company, admin, manifest, chunks)
      second = demo_company_for(organization, "p404-second")
      refresh_practice_choices!(second)
      export_id = "p404-second"
      manifest, chunks = history_export([ history_chunk(export_id, 0, entries: [ history_entry(1) ]) ], export_id: export_id)
      import_history!(second, create(:user, role: :org_admin, organization: organization, company: second), manifest, chunks)
      entry_two = in_company { TimekeepingHistoryEntryRevision.find_by!(company_id: company.id, source_entry_id: 2).id }

      rows = system { [ hour_row!(501, nil, entry_ids: [ 1 ]), hour_row!(501, nil, entry_ids: [ 2 ]) ] }
      enforce_as_runtime_role!

      report = backfill
      expect(report).not_to be_ok
      expect(report.tables["work_hour_rows"]).to include("updated" => 1, "unchanged" => 1)
      expect(report.tables["work_hour_rows"]["unmapped"]).to include("native_entry_ids" => 1)
      system { expect(rows.map { |row| row.reload.native_entry_ids }).to eq([ [], [ entry_two ] ]) }
    end
  end

  describe "the migrated organization end to end" do
    let(:storage_root) { Pathname(Dir.mktmpdir("tax-migration-storage")) }
    let(:company) { demo_company_for(organization, "p404-e2e") }
    let(:admin) { create(:user, role: :org_admin, organization: organization, company: company) }

    before { stub_const("TaxDocumentStorage::LOCAL_ROOT", storage_root) }
    after { FileUtils.rm_rf(storage_root) }

    def staff_login(tax_role = "employee", user: nil)
      user ||= create(:user, organization: organization, company: nil, role: :tax_only)
      grant = system do
        TaxStaffAccessGrant.create!(organization: organization, user: user, tax_role: tax_role, status: "active", granted_at: Time.current)
      end
      [ user, grant ]
    end

    def operation_task_links
      tax_system do
        PracticeOperationTask.for_organization(organization).order(:legacy_source_id)
          .pluck(:legacy_source_id, :legacy_time_entry_id, :linked_time_entry_id, :legacy_readonly)
      end
    end

    # Migrates the synthetic snapshot after importing legacy entries 1 and 2
    # as native history, with linked_time_entry_id changed on the given
    # legacy operation tasks. Returns { legacy entry ID => native entry ID }.
    def migrate!(task_entries = {})
      logins = { admin: staff_login("admin"), employee: staff_login(user: operator), placeholder: staff_login, stale: staff_login }
      snapshot = TaxMigrationFixture.build(large_documents: false, payroll_user_ids: logins.transform_values { |login| login.first.id },
        payroll_grant_ids: logins.transform_values { |login| login.last.id })
      rows = TaxMigration::Source::TABLES.to_h { |table| [ table, snapshot.source.rows(table).map(&:dup) ] }
      rows["operation_tasks"].each { |task| task["linked_time_entry_id"] = task_entries.fetch(task["id"], task["linked_time_entry_id"]) }
      refresh_practice_choices!(company)
      export_id = "p404-e2e-history"
      manifest, chunks = history_export([ history_chunk(export_id, 0, entries: [ history_entry(1), history_entry(2) ]) ],
        export_id: export_id)
      import_history!(company, admin, manifest, chunks)
      entries = TenantScope.with_company(company.id) do
        TimekeepingHistoryEntryRevision.where(company_id: company.id).pluck(:source_entry_id, :id).to_h
      end
      enforce_as_runtime_role!
      expect(TaxMigration::Runner.new(organization: organization, operator: operator, source: TaxMigration::MemorySource.new(rows),
        objects: snapshot.objects, bank_decryptor: snapshot.decryptor, enqueue_scans: false).run!).to be_ok
      entries
    end

    it "fills every table from the migrated crosswalk and history, and a second run writes nothing" do
      seeded = system { TaxMigrationFixture.seed_overlapping_work_hours!(organization) }
      # Legacy task 2 is in the payroll cycle, so it is read-only history.
      entries = migrate!(2 => 2)
      before = work_hours
      tasks_before = operation_task_links

      report = backfill
      expect(report).to be_ok
      expect(report.tables.transform_values { |table| table.except("unmapped") }).to eq(
        "practice_operation_tasks" => { "updated" => 2, "unchanged" => 0, "conflicting" => 0 },
        "timekeeping_work_lines" => { "updated" => 0, "unchanged" => 0, "conflicting" => 0 },
        "work_hour_client_links" => { "updated" => 3, "unchanged" => 0, "conflicting" => 0 },
        "work_hour_rows" => { "updated" => 2, "unchanged" => 0, "conflicting" => 0, "terminated_or_unlinked_staff_rows" => 1 },
        "work_hour_staff_links" => { "updated" => 1, "unchanged" => 1, "conflicting" => 0, "terminated_or_unlinked_staff_rows" => 1 }
      )

      crosswalk = tax_system do
        %w[tax_client practice_service_type practice_service_task tax_user].index_with do |entity_type|
          LegacyTaxIdMapping.native_ids(organization, entity_type)
        end
      end
      expect(legacy_only(work_hours)).to eq(legacy_only(before))
      system do
        expect(seeded[:links].map { |link| link.reload.native_tax_client_id })
          .to eq(crosswalk["tax_client"].values_at(1, 3, 5))
        expect(seeded[:rows].map { |row| row.reload.slice(:native_user_id, :native_tax_client_id, :native_category_id, :native_task_id, :native_entry_ids).values })
          .to eq([ [ operator.id, crosswalk["tax_client"][3], crosswalk["practice_service_type"][2], crosswalk["practice_service_task"][3], [ entries[1] ] ],
            [ nil, crosswalk["tax_client"][3], crosswalk["practice_service_type"][2], crosswalk["practice_service_task"][3], [ entries[2] ] ] ])
      end
      # The migrated task keeps its legacy entry ID and now links the native
      # entry, even though it is read-only history.
      expect(operation_task_links).to eq(tasks_before.map do |source_id, legacy, _, readonly|
        [ source_id, legacy, legacy && entries[legacy], readonly ]
      end)
      expect(operation_task_links.select { |_, legacy, _, _| legacy }.map(&:last)).to contain_exactly(true, false)

      audit = tax_system { TaxAuditLog.where(organization_id: organization.id, action: described_class::ACTION).sole }
      expect(audit).to have_attributes(actor_user_id: operator.id, event_category: "mutation", outcome: "success")
      expect(audit.metadata).to include("ok" => true, "updated" => 8)

      after = work_hours
      second = backfill
      expect(second.updated).to eq(0)
      expect(second.tables.transform_values { |table| table.except("updated", "unchanged") })
        .to eq(report.tables.transform_values { |table| table.except("updated", "unchanged") })
      expect(second.tables.transform_values { |table| table["updated"] + table["unchanged"] })
        .to eq(report.tables.transform_values { |table| table["updated"] + table["unchanged"] })
      expect(work_hours).to eq(after)
    end

    it "links a native entry to one task only, counting the other task that shares its legacy entry" do
      entries = migrate!(3 => 1)

      report = backfill
      expect(report).not_to be_ok
      expect(report.tables["practice_operation_tasks"]).to include("updated" => 1, "conflicting" => 1)
      expect(operation_task_links.map { |source_id, legacy, linked, _| [ source_id, legacy, linked ] })
        .to eq([ [ "1", 1, entries[1] ], [ "2", nil, nil ], [ "3", 1, nil ] ])
    end

    it "leaves another organization's work hours, work lines and tasks untouched" do
      other = create(:organization)
      other_operator = create(:user, organization: other, company: nil, role: :tax_only)
      other_company = demo_company_for(other, "p404-other")
      system { TaxMigrationFixture.seed_overlapping_work_hours!(other) }
      refresh_practice_choices!(other_company)
      other_lines = day_log!(other_company, [ 2, 10, 20 ])
      system { TaxMigrationFixture.seed_overlapping_work_hours!(organization) }
      entries = migrate!
      # The other organization migrates the same legacy IDs, so its crosswalk
      # and its task's legacy entry 1 overlap this organization's.
      snapshot = TaxMigrationFixture.build(large_documents: false)
      TaxMigration::Runner.new(organization: other, operator: other_operator, source: snapshot.source, objects: snapshot.objects,
        bank_decryptor: snapshot.decryptor, enqueue_scans: false).run!
      other_state = lambda do
        hours = system do
          [ WorkHourClientLink, WorkHourStaffLink, WorkHourRow ].map { |model| model.where(organization_id: other.id).order(:id).map(&:attributes) }
        end
        lines = TenantScope.with_company(other_company.id) { TimekeepingWorkLine.where(id: other_lines.map(&:id)).map(&:attributes) }
        tasks = tax_system do
          PracticeOperationTask.for_organization(other).order(:id).pluck(:legacy_time_entry_id, :linked_time_entry_id)
        end
        [ hours, lines, tasks ]
      end
      before = other_state.call
      expect(before.last).to include([ 1, nil ])

      expect(backfill).to be_ok
      expect(operation_task_links.find { |source_id, _, _, _| source_id == "1" }[2]).to eq(entries[1])
      expect(other_state.call).to eq(before)
      expect(before.first.flatten.pluck("native_tax_client_id", "native_user_id").flatten.compact).to be_empty
      expect(before[1].pluck("native_tax_client_id")).to eq([ nil ])
    end
  end

  describe "refusals" do
    def audit_count
      tax_system { TaxAuditLog.where(organization_id: organization.id).count }
    end

    it "refuses a demo or inactive organization and an operator who isn't active staff, before any audit entry" do
      demo = create(:organization, demo: true)
      inactive = create(:organization)
      inactive.update!(status: "inactive")
      client = create(:user, organization: organization, company: nil, role: :tax_client)
      deactivated = create(:user, organization: organization, company: nil, role: :tax_only)
      deactivated.update_columns(active: false)
      logins = %i[client employee portal_employee time_supervisor].map do |role|
        create(:user, organization: organization, company: create(:company, organization: organization), role: role)
      end

      expect { backfill(organization: demo) }.to raise_error(TaxMigration::Refused, /demo organization/)
      expect { backfill(organization: inactive) }.to raise_error(TaxMigration::Refused, /active organization/)
      expect { backfill(operator: client) }.to raise_error(TaxMigration::Refused, /active staff operator/)
      expect { backfill(operator: deactivated) }.to raise_error(TaxMigration::Refused, /active staff operator/)
      logins.each { |login| expect { backfill(operator: login) }.to raise_error(TaxMigration::Refused, /active staff operator/) }
      allow(RlsContextGuard).to receive(:mode).and_return("off")
      expect { backfill }.to raise_error(TaxMigration::Refused, /RLS context guard on/)
      expect([ demo, inactive ].sum { |other| tax_system { TaxAuditLog.where(organization_id: other.id).count } } + audit_count).to eq(0)
    end

    it "refuses when the isolated Tax runtime can't be verified" do
      system { client_link!(1) }
      crosswalk!("tax_client", 1 => 2)
      tax_system { connection.execute("ALTER TABLE legacy_tax_id_mappings NO FORCE ROW LEVEL SECURITY") }
      RlsDatabase.reset_isolated_runtime_cache!

      expect { backfill }.to raise_error(TaxMigration::Refused, /legacy_tax_id_mappings must FORCE row level security/)
      expect(audit_count).to eq(0)
      expect(system { WorkHourClientLink.where(organization_id: organization.id).pluck(:native_tax_client_id) }).to eq([ nil ])
    end
  end
end
