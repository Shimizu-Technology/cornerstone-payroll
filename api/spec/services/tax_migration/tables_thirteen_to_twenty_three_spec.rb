# frozen_string_literal: true

require "rails_helper"

# p4.03 (#995): Tables 13-22 and users (Table 23) of the cornerstone-tax
# migration, field by field, under the real non-owner payroll_app role.
RSpec.describe "TaxMigration Tables 13-23", :rls do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:organization) { create(:organization) }
  let!(:operator) { create(:user, organization: organization, company: nil, role: :tax_only) }
  let(:storage_root) { Pathname(Dir.mktmpdir("tax-migration-storage")) }

  before do
    stub_const("TaxDocumentStorage::LOCAL_ROOT", storage_root)
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    RlsDatabase.reset_isolated_runtime_cache!
  end

  after do
    FileUtils.rm_rf(storage_root)
    RlsDatabase.reset_isolated_runtime_cache!
  end

  def runner(snapshot)
    TaxMigration::Runner.new(organization: organization, operator: operator, source: snapshot.source, objects: snapshot.objects,
      bank_decryptor: snapshot.decryptor, enqueue_scans: false)
  end

  def tax_system(&)
    TenantScope.as_tax_system(reason: "Inspect the migration", actor: "spec", &)
  end

  def staff_login(tax_role = "employee", user: nil, organization: self.organization)
    user ||= create(:user, organization: organization, company: nil, role: :tax_only)
    grant = TenantScope.as_system(reason: "Grant Tax staff access for the spec") do
      TaxStaffAccessGrant.create!(organization: organization, user: user, tax_role: tax_role, status: "active",
        granted_at: Time.current)
    end
    [ user, grant ]
  end

  def revoke!(grant_id)
    TenantScope.as_system(reason: "Revoke Tax staff access for the spec") do
      TaxStaffAccessGrant.where(id: grant_id).update_all(status: "revoked", revoked_at: Time.current)
    end
  end

  def bound_staff(**overrides)
    logins = { admin: staff_login("admin"), employee: staff_login(user: operator), placeholder: staff_login, stale: staff_login }
      .merge(overrides)
    { payroll_user_ids: logins.transform_values { |login| login.first.id }, payroll_grant_ids: logins.transform_values { |login| login.last.id } }
  end

  # The snapshot with some tables' rows changed (each row a Hash).
  def changed(snapshot, **tables)
    rows = TaxMigration::Source::TABLES.to_h { |table| [ table, snapshot.source.rows(table) ] }
    tables.each { |table, change| rows[table.to_s] = change.call(rows[table.to_s].map(&:dup)) }
    TaxMigrationFixture::Snapshot.new(TaxMigration::MemorySource.new(rows), snapshot.objects, snapshot.decryptor)
  end

  def by_legacy(model)
    model.for_organization(organization).index_by(&:legacy_source_id)
  end

  it "maps operations, daily tasks, transmittals, notifications, settings, audit history and users field by field" do
    staff = bound_staff
    ids = staff[:payroll_user_ids]
    # A Payroll login with the portal client's email is never linked by email.
    create(:user, organization: organization, company: nil, role: :tax_client, email: "taxpayer.one@example.test")
    snapshot = TaxMigrationFixture.build(large_documents: false, **staff)
    enforce_as_runtime_role!
    expect(runner(snapshot).run!).to be_ok

    tax_system do
      clients = LegacyTaxIdMapping.native_ids(organization, "tax_client")
      returns = LegacyTaxIdMapping.native_ids(organization, "tax_return")
      template_tasks = LegacyTaxIdMapping.native_ids(organization, "practice_operation_template_task")
      expect(LegacyTaxIdMapping.native_ids(organization, "tax_user")).to eq(1 => ids[:admin], 2 => ids[:employee],
        3 => ids[:placeholder])

      templates = by_legacy(PracticeOperationTemplate)
      expect(templates.fetch("1")).to have_attributes(name: "Monthly bookkeeping", category: "general", is_active: true,
        auto_generate: true, legacy_readonly: false, created_by_id: ids[:admin], recurrence_interval: nil)
      expect(templates.fetch("2")).to have_attributes(category: "payroll", is_active: false, auto_generate: false,
        legacy_readonly: true, recurrence_type: "biweekly")

      tasks = PracticeOperationTemplateTask.for_organization(organization).index_by { |task| task.legacy_source_id.to_i }
      # Task 1's dependency on task 2 came before task 2 itself.
      expect(tasks.fetch(1).dependency_template_task_ids).to eq([ template_tasks.fetch(2) ])
      expect(tasks.fetch(5).dependency_template_task_ids).to eq([ template_tasks.fetch(1), template_tasks.fetch(2) ])
      expect(tasks.fetch(4)).to have_attributes(dependency_template_task_ids: [ template_tasks.fetch(3) ], legacy_readonly: true,
        evidence_required: true, default_assignee_id: ids[:admin], due_offset_value: 4, due_offset_unit: "days",
        due_offset_from: "period_end")
      # 60 legacy hours from cycle_start's UTC midnight land on the Guam date 2 days after period_start.
      expect(tasks.fetch(2)).to have_attributes(default_assignee_id: nil, legacy_readonly: false, due_offset_value: 2,
        due_offset_unit: "days", due_offset_from: "period_start")
      expect(tasks.fetch(5)).to have_attributes(due_offset_value: nil, due_offset_unit: nil, due_offset_from: nil)

      assignments = by_legacy(PracticeClientOperationAssignment)
      expect(assignments.fetch("1")).to have_attributes(tax_client_id: clients.fetch(3), is_active: true, auto_generate: true,
        legacy_readonly: false, excluded_template_task_ids: [ template_tasks.fetch(5), template_tasks.fetch(1) ],
        cadence_type: "monthly", active_from: Date.new(2026, 1, 1), created_by_id: ids[:admin])
      expect(assignments.fetch("2")).to have_attributes(is_active: false, auto_generate: false, legacy_readonly: true)

      cycles = by_legacy(PracticeOperationCycle)
      expect(cycles.fetch("1")).to have_attributes(category: "general", generation_mode: "auto", legacy_readonly: false,
        period_key: "2026-01-01..2026-01-31", practice_client_operation_assignment_id: assignments.fetch("1").id)
      expect(cycles.fetch("2")).to have_attributes(category: "payroll", generation_mode: "legacy_import", legacy_readonly: true)

      operation_tasks = by_legacy(PracticeOperationTask)
      expect(operation_tasks.fetch("1")).to have_attributes(status: "done", assigned_to_id: ids[:employee],
        completed_by_id: ids[:employee], legacy_time_entry_id: 1, linked_time_entry_id: nil, legacy_readonly: false,
        practice_operation_template_task_id: template_tasks.fetch(2), due_on: Date.new(2026, 1, 1))
      expect(operation_tasks.fetch("2")).to have_attributes(assigned_to_id: nil, legacy_readonly: true, status: "not_started")
      expect(operation_tasks.fetch("3")).to have_attributes(status: "done", completed_at: TaxMigrationFixture.at(-19, 1),
        started_at: TaxMigrationFixture.at(-19, 1), proof_url: nil,
        evidence_note: "Legacy proof link: http://files.example.test/close", completed_by_id: ids[:admin])

      daily = by_legacy(PracticeDailyTask)
      expect(daily.fetch("1")).to have_attributes(status: "in_progress", tax_client_id: clients.fetch(1),
        tax_return_id: returns.fetch(1), assigned_to_id: ids[:employee], created_by_id: ids[:admin],
        description: "Form or service: 1040", due_on: Date.new(2026, 1, 12))
      expect(daily.fetch("2")).to have_attributes(status: "completed", completed_at: TaxMigrationFixture.at(-4),
        assigned_to_id: nil, completed_by_id: nil, tax_client_id: nil)
      # The return names its client; the legacy-only review status is normalized.
      expect(daily.fetch("3")).to have_attributes(status: "in_review", title: "Review extension", priority: "urgent",
        tax_client_id: clients.fetch(3), tax_return_id: returns.fetch(3), assigned_to_id: ids[:placeholder],
        description: "Waiting on books\n\nForm or service: 7004")

      transmittals = by_legacy(TaxTransmittal)
      expect(transmittals.fetch("1")).to have_attributes(transmittal_number: "TR-2026-0001", status: "sent",
        sent_at: TaxMigrationFixture.at(-8, 1), created_by_id: ids[:admin], legacy_created_by_name: "Preparer Alpha",
        items: [ { "kind" => "document", "title" => "Signed 1040", "quantity" => 1 } ], sequence_year: nil)
      expect(transmittals.fetch("2")).to have_attributes(transmittal_number: "TR-2026-0002", status: "draft",
        created_by_id: nil, legacy_created_by_name: "Former Reviewer", items: [])
      # Numbering a new transmittal skips the migrated legacy numbers.
      expect(TaxTransmittal.highest_sequence(organization, "TR", 2026)).to eq(2)

      notifications = by_legacy(TaxPracticeNotification)
      expect(notifications.fetch("1")).to have_attributes(kind: "document_request", channel: "email", status: "sent",
        recipient_email: "taxpayer.one@example.test", subject: "Documents needed", tax_return_id: returns.fetch(1),
        metadata: { "legacy_template" => "documents_needed", "legacy_channel" => "email" })
      expect(notifications.fetch("2")).to have_attributes(kind: "return_update", status: "failed",
        failure_reason: "Fixture bounce", sent_at: nil)

      expect(TaxPracticeSetting.for_organization(organization).sole).to have_attributes(firm_name: "Fixture Tax Practice",
        firm_phone: "671-555-0100", firm_email: "office@fixture-practice.example.test")

      audit = TaxAuditLog.where(organization_id: organization.id).where.not(legacy_source_id: nil).index_by(&:legacy_source_id)
      expect(audit.keys).to contain_exactly("1", "2", "6", "9", "10")
      expect(audit.fetch("1")).to have_attributes(action: "legacy.client.updated", actor_type: "staff",
        actor_user_id: ids[:admin], resource_type: "TaxClient", resource_id: clients.fetch(1).to_s,
        tax_client_id: clients.fetch(1), legacy_actor_name: "Preparer Alpha", occurred_at: TaxMigrationFixture.at(-9),
        event_category: "mutation", outcome: "success")
      expect(audit.fetch("2")).to have_attributes(resource_type: "TaxReturn", tax_client_id: clients.fetch(1))
      expect(audit.fetch("6")).to have_attributes(resource_type: "LegacyDocument", resource_id: "legacy-2",
        actor_user_id: ids[:employee])
      expect(audit.fetch("9").metadata).to include("legacy_changes" => { "employment_status" => { "from" => "active",
        "to" => "terminated" } })
      expect(audit.fetch("10")).to have_attributes(actor_type: "tax_client", actor_user_id: nil, legacy_actor_name: "Taxpayer One")
      expect(audit.fetch("10").metadata).to eq(
        "legacy_changes" => { "bank_account_number_encrypted" => TaxAuditLog::REDACTED,
          "notes" => [ nil, "Refund to [REDACTED] / [REDACTED]" ], "due_on" => [ "2026-04-15", "2026-10-15" ] },
        "legacy_note" => "Bank details updated: [REDACTED]", "legacy_auditable_type" => "Client"
      )
      expect(audit.fetch("10").resource_id).to eq(clients.fetch(2).to_s)

      links = TaxClientAccountLink.for_organization(organization).to_a
      expect(links.size).to eq(1)
      expect(links.first).to have_attributes(tax_client_id: clients.fetch(1), status: "invited", user_id: nil,
        relationship: "self", authorization_basis: "self", invited_email: "taxpayer.one@example.test",
        invite_token_digest: nil, invite_expires_at: nil)
    end
  end

  it "never binds terminated, unlinked, revoked, mismatched or other-organization staff, and keeps a binding from moving" do
    other_organization = create(:organization)
    outsider = create(:user, organization: other_organization, company: nil, role: :tax_only)
    staff = bound_staff
    revoked_user, revoked_grant = staff_login
    revoke!(revoked_grant.id)
    _, other_grant = staff_login(user: outsider, organization: other_organization)
    _, mismatched_grant = staff_login
    ids = staff[:payroll_user_ids].merge(placeholder: revoked_user.id)
    grants = staff[:payroll_grant_ids].merge(placeholder: revoked_grant.id)
    snapshot = changed(TaxMigrationFixture.build(large_documents: false, payroll_user_ids: ids, payroll_grant_ids: grants),
      users: lambda do |rows|
        rows + [
          # Another organization's login and grant.
          rows[1].merge("id" => 8, "email" => "outside@example.test", "payroll_user_id" => outsider.id,
            "payroll_grant_id" => other_grant.id),
          # A real grant, but not this user's.
          rows[1].merge("id" => 9, "email" => "mismatch@example.test", "payroll_grant_id" => mismatched_grant.id)
        ]
      end)
    enforce_as_runtime_role!

    report = runner(snapshot).run!
    expect(report).to be_ok
    # Bound: legacy 1 and 2. Names only: the revoked placeholder (3), the
    # terminated reviewer (4), the unlinked grant (6), the other
    # organization (8) and the employee's login with someone else's grant (9).
    expect(report.parity.users).to include("active_staff" => 2, "historical_staff" => 5)
    tax_system do
      expect(LegacyTaxIdMapping.native_ids(organization, "tax_user")).to eq(1 => ids[:admin], 2 => ids[:employee])
    end

    # A legacy login now pointing at another Payroll user fails closed.
    moved = changed(snapshot, users: lambda do |rows|
      rows.map do |row|
        next row.merge("unlinked_payroll_grant_ids" => []) if row["id"] == 4
        next row unless row["id"] == 1

        row.merge("payroll_user_id" => ids[:stale], "payroll_grant_id" => staff[:payroll_grant_ids].fetch(:stale))
      end
    end)
    expect { runner(moved).run! }
      .to raise_error(TaxMigration::RecordFailed, "tax_user legacy row 1 is already mapped elsewhere")
  end

  it "leaves a mapped login unbound once its grant is revoked, and parity still accounts for it" do
    staff = bound_staff
    snapshot = TaxMigrationFixture.build(large_documents: false, **staff)
    runner(snapshot).run!
    revoke!(staff[:payroll_grant_ids].fetch(:admin))

    second = runner(snapshot).run!
    expect(second).to be_ok
    expect(second.adjustments).to include("tax_user_binding_suspended" => 1)
    expect(second.parity.users).to include("active_staff" => 2, "historical_staff" => 3)
    tax_system do
      expect(PracticeOperationTemplate.for_organization(organization).find_by!(legacy_source_id: "1").created_by_id).to be_nil
      # Fixed once written: the daily task keeps its creator.
      expect(PracticeDailyTask.for_organization(organization).find_by!(legacy_source_id: "1").created_by_id)
        .to eq(staff[:payroll_user_ids].fetch(:admin))
    end
  end

  it "fails closed on a transmittal number another transmittal holds and on a dangling template task dependency" do
    snapshot = TaxMigrationFixture.build(large_documents: false)
    runner(snapshot).run!

    taken = changed(snapshot, transmittals: ->(rows) { rows.map { |row| row["id"] == 2 ? row.merge("transmittal_number" => "TR-2026-0001") : row } })
    expect { runner(taken).run! }
      .to raise_error(TaxMigration::RecordFailed, "transmittals legacy row 2 failed: transmittal number held by another transmittal")

    dangling = changed(snapshot, operation_template_tasks: lambda do |rows|
      rows.map { |row| row["id"] == 5 ? row.merge("dependency_template_task_ids" => [ 1, 99 ]) : row }
    end)
    expect { runner(dangling).run! }
      .to raise_error(TaxMigration::RecordFailed, "operation_template_tasks legacy row 5 failed: unmigrated template task 99")
  end

  it "suffixes a template whose name a Payroll template already holds, the same way on every run" do
    tax_system do
      PracticeOperationTemplate.create!(organization: organization, name: "Monthly Bookkeeping", category: "bookkeeping")
    end
    snapshot = TaxMigrationFixture.build(large_documents: false)

    first = runner(snapshot).run!
    expect(first.adjustments).to include("operation_template_name_disambiguated" => 1)
    expect(tax_system { by_legacy(PracticeOperationTemplate).fetch("1").name }).to eq("Monthly bookkeeping (legacy)")
    expect(runner(snapshot).run!.stats["operation_templates"]).to include("created" => 0, "updated" => 0, "unchanged" => 2)
  end

  it "stages one invited link per client and leaves a link staff already invited or activated alone" do
    snapshot = changed(TaxMigrationFixture.build(large_documents: false), users: lambda do |rows|
      rows + [ rows[4].merge("id" => 8, "email" => "second.login@example.test") ]
    end)
    first = runner(snapshot).run!
    expect(first.adjustments).to include("client_users_sharing_client" => 1)
    expect(first.parity.users).to include("invited_clients" => 1, "clients_sharing_client" => 1)

    link = tax_system { TaxClientAccountLink.for_organization(organization).sole }
    # Staff sent a fresh invite from Payroll: a rerun leaves their email and token.
    _raw, digest = TaxClientAccountLink.generate_invite_token
    tax_system { link.update!(invited_email: "new.address@example.test", invite_token_digest: digest, invite_expires_at: 1.day.from_now) }

    second = runner(snapshot).run!
    expect(second.stats["users"]).to include("created" => 0, "updated" => 0)
    expect(tax_system { link.reload }).to have_attributes(invited_email: "new.address@example.test", invite_token_digest: digest)
  end

  it "redacts long digit runs in audit keys, floats and dashed dates, keeps an ISO date, and drops a dotless email" do
    snapshot = changed(TaxMigrationFixture.build(large_documents: false),
      audit_logs: lambda do |rows|
        rows + [ rows[0].merge("id" => 11, "auditable_id" => 10_000_000, "metadata" => nil, "changes_made" => {
          "amounts" => [ 12_345_678.5, 123.5, 12_345_678.0, 9_876_543_210 ],
          "dates" => [ "2026-04-15", "2026-04-15-99" ],
          "by_account" => { "12345678" => "a", "acct 87654321" => "b", "acct 11223344" => "c" }
        }) ]
      end,
      notifications: ->(rows) { rows.map { |row| row["id"] == 2 ? row.merge("recipient" => "admin@localhost") : row } })

    report = runner(snapshot).run!
    expect(report).to be_ok
    expect(report.parity.unredacted_digit_runs).to eq(0)
    tax_system do
      entry = TaxAuditLog.find_by!(organization_id: organization.id, legacy_source_id: "11")
      expect(entry.resource_id).to eq("legacy-10000000")
      expect(entry.metadata).to eq(
        "legacy_changes" => {
          "amounts" => [ TaxAuditLog::REDACTED, 123.5, TaxAuditLog::REDACTED, TaxAuditLog::REDACTED ],
          "dates" => [ "2026-04-15", TaxAuditLog::REDACTED ],
          "by_account" => { "[REDACTED]" => "a", "acct [REDACTED]" => "b", "acct [REDACTED]_2" => "c" }
        },
        "legacy_auditable_type" => "Client"
      )
      expect(by_legacy(TaxPracticeNotification).fetch("2")).to have_attributes(channel: "manual", recipient_email: nil,
        metadata: include("legacy_channel" => "email"))
    end
  end

  it "keeps the whole proof link when it moves into a full evidence note" do
    snapshot = changed(TaxMigrationFixture.build(large_documents: false),
      operation_tasks: ->(rows) { rows.map { |row| row["id"] == 3 ? row.merge("evidence_note" => "n" * 5_000) : row } })
    runner(snapshot).run!

    note = tax_system { by_legacy(PracticeOperationTask).fetch("3").evidence_note }
    expect(note.length).to be <= 5_000
    expect(note).to end_with("\nLegacy proof link: http://files.example.test/close")
    expect(note).to start_with("nnnn")
  end

  it "imports an original daily task before its copy and refuses a task that copies itself" do
    copied = changed(TaxMigrationFixture.build(large_documents: false),
      daily_tasks: ->(rows) { rows.map { |row| row["id"] == 1 ? row.merge("copied_from_id" => 2, "task_date" => Date.new(2026, 1, 13)) : row } })
    expect(runner(copied).run!).to be_ok
    tasks = tax_system { by_legacy(PracticeDailyTask) }
    expect(tasks.fetch("1").copied_from_id).to eq(tasks.fetch("2").id)
    expect(runner(copied).run!.stats["daily_tasks"]).to include("created" => 0, "updated" => 0, "unchanged" => 3)

    looped = changed(TaxMigrationFixture.build(large_documents: false),
      daily_tasks: ->(rows) { rows.map { |row| row["id"] == 3 ? row.merge("copied_from_id" => 3) : row } })
    expect { runner(looped).run! }.to raise_error(TaxMigration::RecordFailed, "daily_tasks legacy row 3 failed: copies itself")
  end

  it "remaps template task dependencies only against this snapshot, in one transaction, and reverses an edge cleanly" do
    base = TaxMigrationFixture.build(large_documents: false)
    template_task_rows = -> { tax_system { PracticeOperationTemplateTask.for_organization(organization).count } }
    crosswalk_rows = -> { tax_system { LegacyTaxIdMapping.native_ids(organization, "practice_operation_template_task").size } }

    # A duplicate title fails row 2 after row 1 is written: neither stays.
    duplicate = changed(base, operation_template_tasks: ->(rows) { rows.map { |row| row["id"] == 2 ? row.merge("title" => "Close books") : row } })
    expect { runner(duplicate).run! }.to raise_error(TaxMigration::RecordFailed, /\Aoperation_template_tasks legacy row 2 failed/)
    expect([ template_task_rows.call, crosswalk_rows.call ]).to eq([ 0, 0 ])

    cyclic = changed(base, operation_template_tasks: ->(rows) { rows.map { |row| row["id"] == 2 ? row.merge("dependency_template_task_ids" => [ 5 ]) : row } })
    expect { runner(cyclic).run! }.to raise_error(TaxMigration::RecordFailed, "operation_template_tasks legacy row 1 failed: dependencies form a cycle")
    expect(template_task_rows.call).to eq(0)

    runner(base).run!
    native = tax_system { LegacyTaxIdMapping.native_ids(organization, "practice_operation_template_task") }

    # Task 5 left the snapshot: its old crosswalk entry never stands in for it.
    without = changed(base, operation_template_tasks: lambda do |rows|
      rows.reject { |row| row["id"] == 5 }.map { |row| row["id"] == 1 ? row.merge("dependency_template_task_ids" => [ 5 ]) : row }
    end, client_operation_assignments: ->(rows) { rows.map { |row| row.merge("excluded_template_task_ids" => []) } })
    expect { runner(without).run! }
      .to raise_error(TaxMigration::RecordFailed, "operation_template_tasks legacy row 1 failed: unmigrated template task 5")

    # 1 -> 2 becomes 2 -> 1 (5 keeps depending on both).
    flipped = changed(base, operation_template_tasks: lambda do |rows|
      rows.map do |row|
        next row.merge("dependency_template_task_ids" => []) if row["id"] == 1
        next row.merge("dependency_template_task_ids" => [ 1 ]) if row["id"] == 2

        row
      end
    end)
    report = runner(flipped).run!
    expect(report).to be_ok
    expect(report.stats["operation_template_tasks"]).to include("created" => 0, "updated" => 2, "unchanged" => 3)
    tax_system do
      tasks = PracticeOperationTemplateTask.for_organization(organization).index_by(&:id)
      expect(tasks.fetch(native.fetch(1)).dependency_template_task_ids).to eq([])
      expect(tasks.fetch(native.fetch(2)).dependency_template_task_ids).to eq([ native.fetch(1) ])
    end
    expect(runner(flipped).run!.stats["operation_template_tasks"]).to include("updated" => 0, "unchanged" => 5)
  end
end
