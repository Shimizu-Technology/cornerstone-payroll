# frozen_string_literal: true

# AIRE-shaped rows (real aire-services structure.sql columns) and the steps to
# import a snapshot, match workers and convert it, for conversion specs.
require_relative "external_workforce_history_helpers"

module ExternalWorkforceConversionHelpers
  include ExternalWorkforceHistoryHelpers

  def aire_category(id, name:, key: nil, is_active: true)
    { "id" => id, "name" => name, "description" => "#{name} work", "is_active" => is_active, "key" => key || name.downcase.tr(" ", "_"),
      "hourly_rate_cents" => 1850 }
  end

  def aire_worker_category(id, user_id:, time_category_id:)
    { "id" => id, "user_id" => user_id, "time_category_id" => time_category_id, "hourly_rate_cents" => 2000 }
  end

  def aire_approval_group(id, user_id:, approval_group:)
    { "id" => id, "user_id" => user_id, "approval_group" => approval_group }
  end

  def aire_preset(id, label:, start_time: "07:00:00", end_time: "15:00:00", position: 1, active: true)
    { "id" => id, "label" => label, "start_time" => start_time, "end_time" => end_time, "position" => position, "active" => active }
  end

  def aire_schedule(id, user_id:, work_date:, start_time: "08:00:00", end_time: "16:30:00", notes: nil, created_by_id: 1)
    { "id" => id, "user_id" => user_id, "work_date" => work_date, "start_time" => start_time, "end_time" => end_time, "notes" => notes,
      "created_by_id" => created_by_id }
  end

  def aire_setting(id, key, value)
    { "id" => id, "key" => key, "value" => value, "description" => key.tr("_", " ") }
  end

  def aire_entry(id, user_id:, work_date: "2026-11-03", clock_in_at: nil, clock_out_at: nil, hours: "8.00", break_minutes: 30, time_category_id: nil,
    approval_status: "pending", overtime_status: "none", schedule_id: nil, approved_by_id: nil, approved_at: nil, approval_note: nil, **extra)
    {
      "id" => id, "user_id" => user_id, "time_category_id" => time_category_id, "work_date" => work_date, "hours" => hours, "description" => "Front desk",
      "break_minutes" => break_minutes, "start_time" => nil, "end_time" => nil, "schedule_id" => schedule_id,
      "clock_in_at" => clock_in_at || "2026-11-02T22:00:00.000Z", "clock_out_at" => clock_out_at || "2026-11-03T06:30:00.000Z",
      "entry_method" => "clock", "status" => "completed", "admin_override" => false, "attendance_status" => "on_time",
      "approval_status" => approval_status, "approved_by_id" => approved_by_id, "approved_at" => approved_at, "approval_note" => approval_note,
      "overtime_status" => overtime_status, "overtime_approved_by_id" => nil, "overtime_approved_at" => nil, "overtime_note" => nil,
      "clock_source" => "kiosk", "effective_rate_cents_snapshot" => 1850, "lock_version" => 1, "overtime_allocation_signature" => nil,
      "allocation_contract_version" => 1, "original_employee_change" => nil, "rejected_employee_change" => nil,
      "employee_corrected_clock_out" => nil, "created_at" => "2026-11-03T06:31:00.000Z", "updated_at" => "2026-11-03T06:31:00.000Z"
    }.merge(extra.stringify_keys)
  end

  def aire_break(id, time_entry_id:, start_time: "2026-11-03T02:00:00.000Z", end_time: "2026-11-03T02:30:00.000Z", duration_minutes: 30)
    { "id" => id, "time_entry_id" => time_entry_id, "start_time" => start_time, "end_time" => end_time, "duration_minutes" => duration_minutes }
  end

  def aire_revision(id, source_time_entry_id:, source_version:, snapshot:, deleted: false, source_user_id: 11, recorded_at: "2026-11-04T01:00:00.000Z")
    { "id" => id, "source_time_entry_id" => source_time_entry_id, "source_version" => source_version, "source_user_id" => source_user_id,
      "source_work_date" => snapshot["work_date"], "deleted" => deleted, "recorded_at" => recorded_at, "snapshot" => snapshot }
  end

  def aire_batch(id, entry_count: 1, undone_at: nil)
    { "id" => id, "public_id" => "rb_#{id}", "actor_id" => 3, "idempotency_key" => "idem-#{id}", "request_fingerprint" => "f" * 8,
      "entry_count" => entry_count, "overtime_count" => 0, "hours" => "8.00", "undone_at" => undone_at, "undone_by_id" => undone_at ? 3 : nil,
      "created_at" => "2026-11-05T01:00:00.000Z" }
  end

  def aire_batch_item(id, review_batch_id:, time_entry_id:, approved_time: true, approved_overtime: false, undone_at: nil)
    { "id" => id, "review_batch_id" => review_batch_id, "time_entry_id" => time_entry_id, "version_before" => 1, "version_after" => 2,
      "approved_time" => approved_time, "approved_overtime" => approved_overtime, "hours" => "8.00", "overtime_hours" => "0.00",
      "before_state" => { "approval_status" => "pending" }, "after_state" => { "approval_status" => "approved" },
      "undone_at" => undone_at, "undone_by_id" => undone_at ? 3 : nil, "created_at" => "2026-11-05T01:00:00.000Z" }
  end

  def aire_leave_audit(id, leave_id, action:, occurred_at:, user_id: 3, note: nil)
    { "id" => id, "auditable_type" => "LeaveRequest", "auditable_id" => leave_id, "action" => action, "user_id" => user_id,
      "changes_made" => note ? { "review_note" => note } : {}, "metadata" => {}, "event_category" => "workflow", "occurred_at" => occurred_at,
      "actor_name" => "Manager", "actor_email" => "manager@example.test", "actor_role" => "manager", "actor_kind" => "user", "source" => "web",
      "subject_name" => "Worker", "outcome" => "success" }
  end

  # Imports the records as a completed snapshot (as the rake task would) and
  # returns it. `key` names the export; later keys sort as newer exports.
  def import_history!(company, admin, records, key: "aire-full-2026-12-07", exported_at: "2026-12-07T09:00:00Z")
    dir = Dir.mktmpdir("ewh-conversion")
    write_bundle(dir, records: records, snapshot_key: key, chunk_size: 50, overrides: { "exported_at" => exported_at })
    result = TenantScope.with_company(company.id) do
      ExternalWorkforceHistory::SnapshotImporter.new.import!(company: company, reader: ExternalWorkforceHistory::BundleReader.new(dir),
        authorize: ->(_locked) { admin })
    end
    ExternalWorkforceSnapshot.find(result[:snapshot_id])
  ensure
    FileUtils.remove_entry(dir) if dir
  end

  def match_worker!(company, admin, source_worker_id, employee)
    TenantScope.with_company(company.id) do
      mapping = ExternalWorkforceIdentityMapping.find_by!(company_id: company.id, source_worker_id: source_worker_id.to_s)
      ExternalWorkforceHistory::IdentityMapper.new.record_disposition!(company: company, mapping_id: mapping.id, disposition: "matched",
        employee_id: employee.id, reason: "Same person per payroll lead", authorize: ->(_locked) { admin })
    end
  end

  # A Payroll employee-app sign-in held by an active user (never created by conversion).
  def link_login!(company, employee, email)
    allow(DemoOutbound).to receive(:allowed?).and_call_original
    allow(DemoOutbound).to receive(:allowed?).with(email).and_return(true)
    user = create(:user, role: :portal_employee, company: company, organization: company.organization, email: email)
    TenantScope.with_company(company.id) { EmployeeAccountLink.create!(company: company, employee: employee, user: user, status: "active") }
    user
  end

  def convert_snapshot!(company, admin, snapshot, limit: nil)
    TenantScope.with_company(company.id) do
      ExternalWorkforceHistory::Conversion::Runner.new.convert!(company: company, snapshot_id: snapshot.id, limit: limit,
        authorize: ->(_locked) { admin })
    end
  end

  def reconcile(company, snapshot)
    TenantScope.with_company(company.id) do
      ExternalWorkforceHistory::Conversion::Reconciliation.new.report(company: company, snapshot_id: snapshot.id)
    end
  end

  def conversion_items(company, snapshot, **filters)
    TenantScope.with_company(company.id) do
      run = ExternalWorkforceConversionRun.find_by!(company_id: company.id, snapshot_id: snapshot.id)
      ExternalWorkforceConversionItem.where(company_id: company.id, run_id: run.id, **filters).order(:id).to_a
    end
  end
end
