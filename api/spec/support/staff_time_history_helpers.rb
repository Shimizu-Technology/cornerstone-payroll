# frozen_string_literal: true

# A Staff Time History v1 export as Cornerstone Tax would produce it, for
# specs that import historical staff time without Tax.
module StaffTimeHistoryHelpers
  HISTORY_USERS = [
    { "id" => 501, "role" => "employee", "email" => "ana@demo-practice.example" },
    { "id" => 502, "role" => "client", "email" => "former-staff@demo-practice.example" }
  ].freeze

  def history_entry(id, overrides = {})
    {
      "id" => id, "work_version" => 0, "user_id" => 501, "work_date" => "2026-03-02",
      "clock_in_at" => "2026-03-02T08:00:00+10:00", "clock_out_at" => "2026-03-02T10:30:00+10:00", "hours" => 2.5,
      "break_minutes" => 0, "entry_method" => "clock", "status" => "completed", "approval_status" => "approved",
      "overtime_status" => nil, "client_id" => 2, "category_id" => 10, "task_id" => 20, "tax_return_id" => nil,
      "period_type" => nil, "period_start" => nil, "locked_at" => nil, "updated_at" => "2026-03-02T10:31:00+10:00",
      "description" => "Bank reconciliation", "allocations" => []
    }.merge(overrides)
  end

  def history_chunk(export_id, index, entries: [], exports: [], practice_references: [])
    { "export_id" => export_id, "index" => index, "entries" => entries, "exports" => exports, "practice_references" => practice_references }
  end

  # Returns [manifest, chunks]. expected defaults to what the chunks hold;
  # pass overrides to make the manifest disagree.
  def history_export(chunks, export_id:, expected: {}, users: HISTORY_USERS)
    entries = chunks.flat_map { |chunk| chunk["entries"] }
    counted = {
      "entries" => entries.length,
      "allocations" => entries.sum { |entry| Array(entry["allocations"]).length },
      "exports" => chunks.sum { |chunk| chunk["exports"].length },
      "practice_references" => chunks.sum { |chunk| chunk["practice_references"].length },
      "recorded_minutes" => entries.sum { |entry| Timekeeping::StaffTimeHistory.minutes_for(entry["hours"]) },
      "by_approval_status" => entries.group_by { |entry| entry["approval_status"] || "none" }.transform_values(&:length)
    }
    manifest = {
      "schema_version" => "1.0", "source" => "cornerstone_tax", "export_id" => export_id,
      "generated_at" => "2026-12-07T00:00:00Z", "range" => { "start" => "2026-01-01", "end" => "2026-11-30" },
      "chunk_count" => chunks.length, "chunk_checksums" => chunks.map { |chunk| Timekeeping::StaffTimeHistory.checksum(chunk) },
      "expected" => counted.merge(expected), "users" => users
    }
    [ manifest, chunks ]
  end

  def history_importer(company, actor)
    Timekeeping::StaffTimeHistory::Importer.new(company: company, actor: actor)
  end

  # Imports every chunk of an export and returns the import.
  def import_history!(company, actor, manifest, chunks)
    TenantScope.with_company(company.id) do
      importer = history_importer(company, actor)
      import = importer.start!(manifest: manifest)
      chunks.each_with_index { |chunk, index| importer.apply_chunk!(import_id: import.id, index: index, chunk: chunk) }
      import.reload
    end
  end

  def link_tax_staff!(company, tax_user_id, employee:, actor:)
    WorkHourStaffLink.create!(organization: company.organization, tax_user_id: tax_user_id, disposition: "employee",
                              employee: employee, linked_by: actor, active: true)
  end
end

RSpec.configure { |config| config.include StaffTimeHistoryHelpers }
