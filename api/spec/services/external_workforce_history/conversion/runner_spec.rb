# frozen_string_literal: true

require "rails_helper"

RSpec.describe ExternalWorkforceHistory::Conversion::Runner do
  include ExternalWorkforceConversionHelpers

  let(:organization) { create(:organization) }
  let(:company) { aire_demo_company(organization: organization) }
  let(:admin) { create(:user, role: :org_admin, organization: organization, company: company, clerk_id: "user_conv_admin") }
  let!(:ana) { create(:employee, company: company, first_name: "Ana", last_name: "Cruz", email: "ana@harborfinch.test") }
  let!(:ben) { create(:employee, company: company, first_name: "Ben", last_name: "Santos", email: "ben@harborfinch.test") }
  let(:rec) { ->(type, payload) { bundle_record(type, payload) } }
  let(:in_company) { ->(&block) { TenantScope.with_company(company.id, &block) } }

  before { enable_phone_clock_for!(company, admin) }

  def worker_rows
    [
      rec.call("worker", aire_worker(11, first_name: "Ana", last_name: "Cruz", email: "ana@harborfinch.test", uuid: "11111111-1111-4111-8111-111111111111").merge("approval_group" => "Front desk")),
      rec.call("worker", aire_worker(12, first_name: "Ben", last_name: "Santos", email: "ben@harborfinch.test", uuid: "22222222-2222-4222-8222-222222222222").merge("role" => "manager"))
    ]
  end

  def base_history
    worker_rows + [
      rec.call("time_category", aire_category(1, name: "Front desk", key: "front_desk")),
      rec.call("time_category", aire_category(2, name: "Kitchen", key: "kitchen", is_active: false)),
      rec.call("worker_time_category", aire_worker_category(21, user_id: 11, time_category_id: 1)),
      rec.call("worker_approval_group", aire_approval_group(31, user_id: 12, approval_group: "Front desk")),
      rec.call("schedule_time_preset", aire_preset(41, label: "Opening")),
      rec.call("schedule", aire_schedule(51, user_id: 11, work_date: "2026-11-03", notes: "Cover the desk")),
      rec.call("setting", aire_setting(81, "site_name", "Harbor Finch Cafe")),
      rec.call("setting", aire_setting(82, "location_latitude", "13.4443")),
      rec.call("setting", aire_setting(83, "location_longitude", "144.7937")),
      rec.call("setting", aire_setting(84, "location_radius_meters", "120")),
      rec.call("setting", aire_setting(85, "location_enforcement", "flag"))
    ]
  end

  def convert_ready!(records = base_history, key: "aire-full-2026-12-07", exported_at: "2026-12-07T09:00:00Z")
    snapshot = import_history!(company, admin, records, key: key, exported_at: exported_at)
    match_worker!(company, admin, 11, ana)
    match_worker!(company, admin, 12, ben)
    [ snapshot, convert_snapshot!(company, admin, snapshot) ]
  end

  def counts
    in_company.call do
      { shifts: TimekeepingShift.count, punches: TimekeepingPunch.count, breaks: TimekeepingBreak.count, categories: TimekeepingWorkCategory.count,
        schedules: TimekeepingScheduledShift.count, leave: TimekeepingLeaveRequest.count, events: TimekeepingLeaveRequestEvent.count,
        presets: TimekeepingSchedulePreset.count, sites: TimekeepingSite.count, groups: TimekeepingReviewGroup.count,
        assignments: TimekeepingWorkerAssignment.count, decisions: TimekeepingShiftReviewDecision.count,
        corrections: TimekeepingShiftCorrection.count, items: ExternalWorkforceConversionItem.count }
    end
  end

  it "converts sites, categories, workers, presets and schedules with source identity and the original evidence untouched" do
    snapshot = import_history!(company, admin, base_history)
    evidence = in_company.call { ExternalWorkforceSnapshotRecord.order(:id).pluck(:id, :payload_sha256, :canonical_payload) }
    match_worker!(company, admin, 11, ana)
    match_worker!(company, admin, 12, ben)
    result = convert_snapshot!(company, admin, snapshot)

    expect(result).to include(status: "completed")
    items = conversion_items(company, snapshot)
    expect(items.map(&:disposition).uniq).to eq(%w[converted])
    expect(items.size).to eq(base_history.size)
    in_company.call do
      front = TimekeepingWorkCategory.find_by!(name: "Front desk")
      expect(front).to have_attributes(code: "front_desk", status: "active")
      expect(TimekeepingWorkCategory.find_by!(name: "Kitchen")).to have_attributes(status: "archived", archived_by_user_id: admin.id)
      expect(TimekeepingSite.sole).to have_attributes(name: "Harbor Finch Cafe", latitude: BigDecimal("13.4443"), geofence_radius_meters: 120, status: "active")
      expect(TimekeepingLocationPolicy.sole.enforcement).to eq("flag")
      expect(TimekeepingSchedulePreset.sole).to have_attributes(name: "Opening", start_time_minutes: 420, end_time_minutes: 900)
      shift = TimekeepingScheduledShift.sole
      expect(shift).to have_attributes(employee_id: ana.id, work_date: Date.new(2026, 11, 3), status: "scheduled")
      expect(shift.starts_at).to eq(Time.utc(2026, 11, 2, 22, 0))
      expect(shift.ends_at).to eq(Time.utc(2026, 11, 3, 6, 30))
      assignment = TimekeepingWorkerAssignment.active.sole
      expect(assignment).to have_attributes(employee_id: ana.id, review_group_id: TimekeepingReviewGroup.find_by!(name: "Front desk").id)
      expect(assignment.work_categories).to contain_exactly(front)
      expect(assignment.sites).to contain_exactly(TimekeepingSite.sole)

      # Every outcome keeps the source identity and the checksum it converted.
      worker_item = ExternalWorkforceConversionItem.find_by!(record_type: "worker", source_id: "11")
      expect(worker_item).to have_attributes(target_type: "TimekeepingClockSubject", payload_sha256: ExternalWorkforceSnapshotRecord.find(worker_item.source_record_id).payload_sha256)
      expect(ExternalWorkforceConversionItem.find_by!(record_type: "schedule", source_id: "51").target).to eq(shift)
      # The stored evidence is byte-for-byte what was imported.
      expect(ExternalWorkforceSnapshotRecord.order(:id).pluck(:id, :payload_sha256, :canonical_payload)).to eq(evidence)
    end
  end

  it "keeps AIRE roles as facts and reviewer candidates and never grants access or touches a sign-in" do
    _snapshot, _result = convert_ready!
    in_company.call do
      manager = ExternalWorkforceConversionItem.find_by!(record_type: "worker", source_id: "12")
      expect(manager.facts).to include("aire_role" => "manager", "suggested_payroll_role" => "time_supervisor", "privilege_granted" => false)
      candidate = ExternalWorkforceConversionItem.find_by!(record_type: "worker_approval_group", source_id: "31")
      expect(candidate.facts).to include("reviewer_access_granted" => false, "aire_role" => "manager")
      expect(TimekeepingReviewGroupReviewer.count).to eq(0)
      expect(EmployeeAccountLink.count).to eq(0)
      expect(ExternalWorkforceConversionLink.where(link_type: "reviewer_candidate").sole.details).to include("granted" => false)
    end
  end

  it "is idempotent: converting again changes nothing and never duplicates a native record" do
    snapshot, = convert_ready!
    before = counts
    again = convert_snapshot!(company, admin, snapshot)
    expect(again).to include(status: "completed", attempt_count: 2, processed: 0)
    expect(counts).to eq(before)
  end

  it "resumes a partial conversion from where it stopped without repeating converted records" do
    snapshot = import_history!(company, admin, base_history)
    match_worker!(company, admin, 11, ana)
    match_worker!(company, admin, 12, ben)
    first = convert_snapshot!(company, admin, snapshot, limit: 3)
    expect(first).to include(status: "in_progress", processed: 3)
    expect(conversion_items(company, snapshot).size).to be < base_history.size
    partial = counts

    resumed = convert_snapshot!(company, admin, snapshot)
    expect(resumed).to include(status: "completed", attempt_count: 2)
    expect(conversion_items(company, snapshot).map(&:disposition).uniq).to eq(%w[converted])
    expect(counts[:categories]).to eq(2)
    expect(counts[:items]).to be > partial[:items]
    expect(in_company.call { TimekeepingWorkCategory.where(name: "Front desk").count }).to eq(1)
  end

  it "leaves unmapped workers' records unmatched with an owner, then converts them after the worker is matched" do
    records = base_history + [
      rec.call("worker", aire_worker(13, first_name: "Cara", last_name: "Diaz", uuid: "33333333-3333-4333-8333-333333333333")),
      rec.call("schedule", aire_schedule(53, user_id: 13, work_date: "2026-11-04")),
      rec.call("time_entry", aire_entry(503, user_id: 13, approval_status: "pending"))
    ]
    snapshot = import_history!(company, admin, records)
    match_worker!(company, admin, 11, ana)
    match_worker!(company, admin, 12, ben)
    result = convert_snapshot!(company, admin, snapshot)
    expect(result).to include(status: "completed_with_exceptions")
    open_items = conversion_items(company, snapshot).select { |item| item.disposition == "unmatched" }
    expect(open_items.map { |item| [ item.record_type, item.source_id ] }).to contain_exactly(%w[worker 13], %w[schedule 53], %w[time_entry 503])
    expect(open_items).to all(have_attributes(owner: "worker_mapping", reason_code: "worker_not_matched"))
    expect(open_items.first.reason).to include("Cara").or include("AIRE worker 13")
    before = counts

    cara = create(:employee, company: company, first_name: "Cara", last_name: "Diaz")
    match_worker!(company, admin, 13, cara)
    retry_result = convert_snapshot!(company, admin, snapshot)
    expect(retry_result).to include(status: "completed", attempt_count: 2)
    items = conversion_items(company, snapshot)
    expect(items.map(&:disposition).uniq).to eq(%w[converted])
    expect(counts).to include(shifts: before[:shifts] + 1, schedules: before[:schedules] + 1, categories: before[:categories])
  end

  it "refuses an older snapshot once a newer one has converted and supersedes its run" do
    older = import_history!(company, admin, base_history, key: "aire-old", exported_at: "2026-12-01T09:00:00Z")
    newer = import_history!(company, admin, base_history, key: "aire-new", exported_at: "2026-12-08T09:00:00Z")
    match_worker!(company, admin, 11, ana)
    match_worker!(company, admin, 12, ben)
    convert_snapshot!(company, admin, newer)
    before = counts

    expect { convert_snapshot!(company, admin, older) }.to raise_error(ExternalWorkforceHistory::Error) { |error|
      expect(error.code).to eq("stale_snapshot")
      expect(error.status).to eq(:conflict)
    }
    expect(counts).to eq(before)
    expect(in_company.call { ExternalWorkforceConversionRun.where(snapshot_id: older.id).count }).to eq(0)
  end

  it "supersedes an older snapshot's unfinished run when a newer snapshot starts converting" do
    older = import_history!(company, admin, base_history, key: "aire-old", exported_at: "2026-12-01T09:00:00Z")
    newer = import_history!(company, admin, base_history, key: "aire-new", exported_at: "2026-12-08T09:00:00Z")
    match_worker!(company, admin, 11, ana)
    match_worker!(company, admin, 12, ben)
    convert_snapshot!(company, admin, older, limit: 2)
    expect(in_company.call { ExternalWorkforceConversionRun.find_by!(snapshot_id: older.id).status }).to eq("in_progress")

    convert_snapshot!(company, admin, newer)
    expect(in_company.call { ExternalWorkforceConversionRun.find_by!(snapshot_id: older.id).status }).to eq("superseded")
    expect { convert_snapshot!(company, admin, older) }.to raise_error(ExternalWorkforceHistory::Error) { |error| expect(error.code).to eq("stale_snapshot") }
  end

  it "skips records an earlier snapshot already converted and flags a record whose source changed" do
    first = import_history!(company, admin, base_history, key: "aire-a", exported_at: "2026-12-01T09:00:00Z")
    match_worker!(company, admin, 11, ana)
    match_worker!(company, admin, 12, ben)
    convert_snapshot!(company, admin, first)
    changed = base_history.map do |record|
      next record unless record["record_type"] == "time_category" && record["source_id"] == "1"

      rec.call("time_category", aire_category(1, name: "Front desk", key: "front_desk").merge("description" => "Edited in AIRE"))
    end
    second = import_history!(company, admin, changed, key: "aire-b", exported_at: "2026-12-08T09:00:00Z")
    before = counts
    result = convert_snapshot!(company, admin, second)

    expect(result[:status]).to eq("completed_with_exceptions")
    items = conversion_items(company, second)
    expect(items.count { |item| item.disposition == "skipped_existing" }).to eq(base_history.size - 1)
    changed_item = items.find { |item| item.disposition == "unmatched" }
    expect(changed_item).to have_attributes(record_type: "time_category", source_id: "1", reason_code: "source_changed_since_conversion", owner: "operator")
    expect(counts.except(:items)).to eq(before.except(:items))
    expect(in_company.call { ExternalWorkforceConversionRun.find_by!(snapshot_id: first.id).status }).to eq("superseded")
  end

  it "reports a native name conflict as unmatched instead of renaming or merging" do
    in_company.call { TimekeepingWorkCategory.create!(company: company, name: "Front desk", created_by_user: admin) }
    snapshot, = convert_ready!
    item = conversion_items(company, snapshot).find { |row| row.record_type == "time_category" && row.source_id == "1" }
    expect(item).to have_attributes(disposition: "unmatched", reason_code: "native_name_conflict", owner: "operator")
    # The worker's category assignment waits on the category instead of guessing.
    child = conversion_items(company, snapshot).find { |row| row.record_type == "worker_time_category" }
    expect(child).to have_attributes(disposition: "unmatched", reason_code: "category_unmatched")
  end

  it "does not overwrite a worker's existing native assignment" do
    in_company.call do
      subject = TimekeepingClockSubject.create!(company: company, subject_kind: "employee", employee: ana)
      TimekeepingWorkerAssignment.create!(company: company, clock_subject: subject, employee: ana, status: "active", version: 1,
        assigned_by_user: admin, assigned_at: Time.current)
    end
    snapshot, = convert_ready!
    worker = conversion_items(company, snapshot).find { |row| row.record_type == "worker" && row.source_id == "11" }
    expect(worker).to have_attributes(disposition: "unmatched", reason_code: "native_assignment_exists")
    expect(in_company.call { TimekeepingWorkerAssignment.where(employee_id: ana.id).count }).to eq(1)
  end

  it "marks an interrupted run failed, keeps the committed batches, and resumes without duplicates" do
    snapshot = import_history!(company, admin, base_history)
    match_worker!(company, admin, 11, ana)
    match_worker!(company, admin, 12, ben)
    convert_snapshot!(company, admin, snapshot, limit: 3)
    committed = counts

    allow_any_instance_of(ExternalWorkforceHistory::Conversion::ItemWriter).to receive(:process).and_wrap_original do |original, record|
      raise IOError, "connection lost" if record.record_type == "schedule"

      original.call(record)
    end
    expect { convert_snapshot!(company, admin, snapshot) }.to raise_error(IOError)
    run = in_company.call { ExternalWorkforceConversionRun.find_by!(snapshot_id: snapshot.id) }
    expect(run).to have_attributes(status: "failed", failure_code: "interrupted")
    expect(counts[:categories]).to be >= committed[:categories]

    allow_any_instance_of(ExternalWorkforceHistory::Conversion::ItemWriter).to receive(:process).and_call_original
    resumed = convert_snapshot!(company, admin, snapshot)
    expect(resumed).to include(status: "completed", attempt_count: 2)
    expect(conversion_items(company, snapshot).map(&:disposition).uniq).to eq(%w[converted])
    expect(in_company.call { [ TimekeepingWorkCategory.count, TimekeepingSite.count, TimekeepingScheduledShift.count ] }).to eq([ 2, 1, 1 ])
  end

  it "records a failed record whose stored bytes no longer match, and converts it on a later attempt" do
    snapshot = import_history!(company, admin, base_history)
    match_worker!(company, admin, 11, ana)
    match_worker!(company, admin, 12, ben)
    allow_any_instance_of(ExternalWorkforceSnapshotRecord).to receive(:checksum_verified?).and_wrap_original do |original|
      original.receiver.record_type == "schedule_time_preset" ? false : original.call
    end
    result = convert_snapshot!(company, admin, snapshot)
    expect(result[:status]).to eq("completed_with_exceptions")
    failed = conversion_items(company, snapshot).find { |row| row.disposition == "failed" }
    expect(failed).to have_attributes(record_type: "schedule_time_preset", reason_code: "evidence_checksum_mismatch", owner: "engineering")
    expect(in_company.call { TimekeepingSchedulePreset.count }).to eq(0)

    allow_any_instance_of(ExternalWorkforceSnapshotRecord).to receive(:checksum_verified?).and_call_original
    convert_snapshot!(company, admin, snapshot)
    expect(conversion_items(company, snapshot).find { |row| row.record_type == "schedule_time_preset" }).to have_attributes(disposition: "converted")
    expect(in_company.call { TimekeepingSchedulePreset.count }).to eq(1)
  end
end
