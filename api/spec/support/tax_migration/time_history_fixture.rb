# frozen_string_literal: true

# The synthetic cornerstone-tax snapshot (TaxMigrationFixture) with Tax's
# timekeeping tables as Tax keeps them, for the p4.07 Staff Time History
# rehearsal specs: a clock entry linked to a return and an operation task, a
# duration-only one with two work lines and a correction reason, a break,
# and a saved export protecting both (plus one outside the range). Every
# value is invented.
module TaxMigrationTimeHistoryFixture
  CORRECTION = "Client asked to move the afternoon hours"

  module_function

  def build(base = TaxMigrationFixture.build(large_documents: false))
    rows = TaxMigration::Source::TABLES.to_h { |table| [ table, base.source.rows(table) ] }
    stamps = TaxMigrationFixture.stamps(-15)
    rows["time_entries"] = [
      { "id" => 1, "user_id" => 2, "client_id" => 3, "work_date" => Date.new(2026, 1, 10), "hours" => BigDecimal("1.5"),
        "work_version" => 1, "clock_in_at" => Time.utc(2026, 1, 9, 22), "clock_out_at" => Time.utc(2026, 1, 9, 23, 30),
        "start_time" => "22:00:00", "end_time" => "23:30:00", "break_minutes" => 0, "entry_method" => "clock",
        "status" => "completed", "approval_status" => "approved", "overtime_status" => nil, "service_type_id" => 2,
        "service_task_id" => 3, "time_category_id" => 1, "tax_return_id" => 3, "period_type" => nil, "period_start" => nil,
        "locked_at" => nil, "description" => "Bank reconciliation for the owner", **stamps },
      { "id" => 2, "user_id" => 4, "client_id" => 3, "work_date" => Date.new(2026, 1, 11), "hours" => BigDecimal("2.25"),
        "work_version" => 3, "clock_in_at" => nil, "clock_out_at" => nil, "start_time" => nil, "end_time" => nil,
        "break_minutes" => nil, "entry_method" => "manual", "status" => "completed", "approval_status" => "pending",
        "overtime_status" => nil, "service_type_id" => 2, "service_task_id" => 3, "time_category_id" => 1, "tax_return_id" => nil,
        "period_type" => "quarter", "period_start" => Date.new(2026, 1, 1), "locked_at" => TaxMigrationFixture.at(-14),
        "description" => nil, **stamps }
    ]
    rows["time_entry_allocations"] = [
      { "id" => 12, "time_entry_id" => 2, "position" => 1, "hours" => BigDecimal("1.25"), "client_id" => 1, "service_type_id" => 2,
        "service_task_id" => nil, "period_type" => nil, "period_start" => nil, "description" => "Second line", **stamps },
      { "id" => 11, "time_entry_id" => 2, "position" => 0, "hours" => BigDecimal("1.0"), "client_id" => 3, "service_type_id" => 2,
        "service_task_id" => 3, "period_type" => nil, "period_start" => nil, "description" => nil, **stamps }
    ]
    rows["time_entry_breaks"] = [
      { "id" => 1, "time_entry_id" => 1, "start_time" => Time.utc(2026, 1, 9, 22, 30), "end_time" => Time.utc(2026, 1, 9, 22, 45),
        "duration_minutes" => 15, **stamps }
    ]
    rows["report_exports"] = [
      { "id" => 1, "public_id" => "rex_p407_0001", "export_type" => "payroll_hours_pdf", "checksum" => "b" * 64, "state" => "active",
        "readiness_status" => "complete", "protects_entries" => true, "start_date" => Date.new(2026, 1, 1),
        "end_date" => Date.new(2026, 1, 15), "generated_at" => TaxMigrationFixture.at(-13), "stale_at" => nil, "stale_reason" => nil,
        "entry_ids" => [ 1, 2 ], "summary" => { "total_hours" => 3.75 }, "entry_snapshot" => [], "filters" => {}, **stamps },
      { "id" => 2, "public_id" => "rex_p407_0002", "export_type" => "payroll_hours_pdf", "checksum" => "c" * 64, "state" => "active",
        "readiness_status" => "complete", "protects_entries" => false, "start_date" => Date.new(2025, 1, 1),
        "end_date" => Date.new(2025, 1, 15), "generated_at" => TaxMigrationFixture.at(-200), "stale_at" => nil,
        "stale_reason" => nil, "entry_ids" => [], "summary" => {}, **stamps }
    ]
    rows["audit_logs"] += [
      { "id" => 11, "auditable_type" => "TimeEntry", "auditable_id" => 2, "action" => "updated", "user_id" => 1,
        "changes_made" => {}, "metadata" => "2.25h on 2026-01-11; correction reason: #{CORRECTION}", **TaxMigrationFixture.stamps(-12) }
    ]
    TaxMigrationFixture::Snapshot.new(TaxMigration::MemorySource.new(rows), base.objects, base.decryptor)
  end
end
