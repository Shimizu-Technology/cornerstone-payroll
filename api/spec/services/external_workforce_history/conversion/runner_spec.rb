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

  it "refuses to convert for a real company while earlier payroll has no commit seal, and creates no clock subject" do
    create(:pay_period, company: company, status: "committed", committed_at: Time.current, pay_date: Date.new(2026, 11, 13),
      start_date: Date.new(2026, 10, 25), end_date: Date.new(2026, 11, 7))
    # A demo company stands in for a real one here: conversion is set up the same way.
    allow(Timekeeping::GoLiveGuard).to receive(:applies_to?).and_call_original
    allow(Timekeeping::GoLiveGuard).to receive(:applies_to?).with(have_attributes(id: company.id)).and_return(true)
    subjects = -> { in_company.call { TimekeepingClockSubject.where(company_id: company.id).count } }
    before = subjects.call

    # W-F PR 4: a real company with an AIRE snapshot is refused first because
    # converted history isn't kept apart from clock time yet (W-F PR 5).
    allow(Timekeeping::GoLiveGuard).to receive(:converted_history_excluded?).and_return(false)
    expect { convert_ready! }.to raise_error(ExternalWorkforceHistory::Error) { |error|
      expect(error.code).to eq(Timekeeping::GoLiveGuard::AIRE_CODE)
      expect(error.status).to eq(:conflict)
      expect(error.message).to eq(Timekeeping::GoLiveGuard::AIRE_MESSAGE)
    }
    expect(subjects.call).to eq(before)

    # Once PR 5 lifts that, the earlier-payroll blocker still refuses.
    allow(Timekeeping::GoLiveGuard).to receive(:converted_history_excluded?).and_return(true)
    expect { convert_ready! }.to raise_error(ExternalWorkforceHistory::Error) { |error|
      expect(error.code).to eq("earlier_payroll_unsealed")
      expect(error.status).to eq(:conflict)
      expect(error.message).to start_with("Time tracking can't start for this company yet.")
    }
    expect(subjects.call).to eq(before)
  end

  it "still converts for a demo company with unsealed earlier payroll" do
    create(:pay_period, company: company, status: "committed", committed_at: Time.current, pay_date: Date.new(2026, 11, 13),
      start_date: Date.new(2026, 10, 25), end_date: Date.new(2026, 11, 7))
    _snapshot, result = convert_ready!
    expect(result).to be_present
  end

  context "with a pre-v4 commit seal" do
    let(:period) do
      create(:pay_period, :committed, company: company, start_date: Date.new(2026, 11, 4),
        end_date: Date.new(2026, 11, 17), pay_date: Date.new(2026, 11, 20))
    end

    before do
      in_company.call do
        PayrollSourceSeal.create!(company: company, pay_period: period, stage: "commit", sealed_by: admin,
          sealed_at: period.committed_at, spanning_started_on: Date.new(2026, 11, 1),
          spanning_ended_on: Date.new(2026, 11, 21), material_ended_on: period.end_date,
          payable_revision_digest: "a" * 64, source_digest: "b" * 64, evidence: { "version" => 3 })
      end
    end

    it "refuses the entire conversion before any write when a snapshot shift overlaps the sealed dates" do
      # In Guam the shift starts before the seal's leading workweek and ends inside it.
      overnight = aire_entry(503, user_id: 11, work_date: "2026-10-31", clock_in_at: "2026-10-31T13:30:00Z",
        clock_out_at: "2026-10-31T15:30:00Z", hours: "2", break_minutes: 0)
      snapshot = import_history!(company, admin, base_history + [ rec.call("time_entry", overnight) ])
      match_worker!(company, admin, 11, ana)
      before_counts = counts

      expect { convert_snapshot!(company, admin, snapshot, limit: 1) }.to raise_error(ExternalWorkforceHistory::Error) { |error|
        expect(error.code).to eq("conversion_overlaps_older_payroll_seal")
        expect(error.status).to eq(:conflict)
        expect(error.message).to include("Nov 1, 2026", "Nov 21, 2026", "new snapshot")
      }
      expect(counts).to eq(before_counts)
      in_company.call do
        expect(ExternalWorkforceConversionRun.where(snapshot_id: snapshot.id)).to be_empty
        expect(TimekeepingClockSubject.where(company_id: company.id)).to be_empty
      end
    end

    it "can convert a snapshot with time outside the sealed dates" do
      earlier = aire_entry(503, user_id: 11, work_date: "2026-10-30", clock_in_at: "2026-10-29T22:00:00Z",
        clock_out_at: "2026-10-30T06:30:00Z")
      _snapshot, result = convert_ready!(base_history + [ rec.call("time_entry", earlier) ])

      expect(result).to include(status: "completed")
      expect(in_company.call { TimekeepingShift.sole.clock_in_work_date }).to eq(Date.new(2026, 10, 30))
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

  # With no schedule to hold a worker to, every shift would wait for a manager.
  describe "Flexible hours" do
    # Ana and Ben both in an approval group, and nobody on AIRE's schedule.
    def unscheduled_history
      ben_row = rec.call("worker", worker_rows.last.fetch("payload").merge("approval_group" => "Front desk"))
      base_history.reject { |row| row["record_type"] == "schedule" || row["source_id"] == "12" } + [ ben_row ]
    end

    def flexible(employee)
      in_company.call { TimekeepingWorkerAssignment.active.find_by!(company_id: company.id, employee_id: employee.id).flexible_hours }
    end

    it "is given to converted workers when the company doesn't require schedules and they have none, and the report counts them" do
      snapshot, = convert_ready!(unscheduled_history)

      expect([ flexible(ana), flexible(ben) ]).to eq([ true, true ])
      expect(reconcile(company, snapshot)[:flexible_hours]).to include(workers_set_up: 2, given_flexible_hours: 2,
        note: a_string_starting_with("2 of 2 converted workers were given Flexible hours"))
    end

    it "isn't given to a worker AIRE has on the schedule lately or ahead" do
      coming = (PayrollBusinessClock.today + 3).iso8601
      snapshot, = convert_ready!(unscheduled_history + [ rec.call("schedule", aire_schedule(51, user_id: 11, work_date: coming)) ])

      expect([ flexible(ana), flexible(ben) ]).to eq([ false, true ])
      expect(reconcile(company, snapshot)[:flexible_hours]).to include(workers_set_up: 2, given_flexible_hours: 1)
    end

    it "isn't given at a company that requires a scheduled shift" do
      in_company.call { TimekeepingClockRule.create!(company: company, schedule_required: true, updated_by_user: admin) }
      snapshot, = convert_ready!(unscheduled_history)

      expect([ flexible(ana), flexible(ben) ]).to eq([ false, false ])
      expect(reconcile(company, snapshot)[:flexible_hours]).to include(workers_set_up: 2, given_flexible_hours: 0)
    end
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

  describe "retrying children of a record that already converted" do
    it "converts the category and then the worker's category assignment without creating the worker again" do
      in_company.call { TimekeepingWorkCategory.create!(company: company, name: "Front desk", created_by_user: admin) }
      snapshot, = convert_ready!
      first = conversion_items(company, snapshot)
      worker = first.find { |row| row.record_type == "worker" && row.source_id == "11" }
      expect(worker).to have_attributes(disposition: "converted")
      expect(first.find { |row| row.record_type == "worker_time_category" }).to have_attributes(disposition: "unmatched", reason_code: "category_unmatched")
      expect(first.find { |row| row.record_type == "time_category" && row.source_id == "1" }).to have_attributes(disposition: "unmatched", reason_code: "native_name_conflict")
      subject_id = worker.target_id
      before = counts

      # The operator archives the native category that was in the way.
      in_company.call { TimekeepingWorkCategory.find_by!(name: "Front desk").update!(status: "archived", archived_at: Time.current, archived_by_user: admin) }
      retried = convert_snapshot!(company, admin, snapshot)

      expect(retried).to include(status: "completed", attempt_count: 2)
      items = conversion_items(company, snapshot)
      expect(items.map(&:disposition).uniq).to eq(%w[converted])
      expect(items.find { |row| row.record_type == "worker" && row.source_id == "11" }).to have_attributes(target_id: subject_id, attempt_count: 1)
      in_company.call do
        category = TimekeepingWorkCategory.where(name: "Front desk", status: "active").sole
        assignment = TimekeepingWorkerAssignment.active.sole
        expect(assignment.work_categories).to contain_exactly(category)
        expect(ExternalWorkforceConversionItem.find_by!(record_type: "worker_time_category", source_id: "21").target).to eq(assignment.assignment_categories.sole)
        expect(TimekeepingClockSubject.where(employee_id: ana.id).count).to eq(1)
      end
      expect(counts).to include(assignments: before[:assignments], groups: before[:groups], categories: before[:categories] + 1)
      expect(retried[:summary]).to include("remaining_units" => 0)
    end

    it "does not attempt a converted record again once its children have all converted" do
      snapshot, = convert_ready!
      before = counts
      expect_any_instance_of(ExternalWorkforceHistory::Conversion::ItemWriter).not_to receive(:process)
      convert_snapshot!(company, admin, snapshot)
      expect(counts).to eq(before)
    end
  end

  describe "chunked conversion" do
    it "keeps advancing past records that stay unmatched until the run finishes" do
      in_company.call { %w[Alpha Beta Gamma].each { |name| TimekeepingWorkCategory.create!(company: company, name: name, created_by_user: admin) } }
      records = worker_rows + %w[Alpha Beta Gamma Delta Echo Foxtrot].each_with_index.map do |name, index|
        rec.call("time_category", aire_category(index + 1, name: name))
      end
      snapshot = import_history!(company, admin, records)
      match_worker!(company, admin, 11, ana)
      match_worker!(company, admin, 12, ben)

      seen = []
      statuses = []
      10.times do
        result = convert_snapshot!(company, admin, snapshot, limit: 2)
        statuses << result[:status]
        seen << conversion_items(company, snapshot).size
        break unless result[:status] == "in_progress"
      end

      # 8 records, 2 per call: every call reaches two records it has never attempted.
      expect(seen).to eq([ 2, 4, 6, 8 ])
      expect(statuses.last).to eq("completed_with_exceptions")
      items = conversion_items(company, snapshot)
      expect(items.select { |row| row.disposition == "unmatched" }.map(&:source_id)).to contain_exactly("1", "2", "3")
      expect(items.select { |row| row.record_type == "time_category" && row.disposition == "converted" }.map(&:source_id)).to contain_exactly("4", "5", "6")
      expect(in_company.call { TimekeepingWorkCategory.where(name: %w[Delta Echo Foxtrot]).count }).to eq(3)
    end

    it "re-attempts earlier unmatched records only after every record has been attempted, and a later call retries them all" do
      in_company.call { TimekeepingWorkCategory.create!(company: company, name: "Alpha", created_by_user: admin) }
      records = [ rec.call("time_category", aire_category(1, name: "Alpha")), rec.call("time_category", aire_category(2, name: "Beta")),
                  rec.call("time_category", aire_category(3, name: "Gamma")) ]
      snapshot = import_history!(company, admin, records)
      convert_snapshot!(company, admin, snapshot, limit: 1)
      convert_snapshot!(company, admin, snapshot, limit: 1)
      third = convert_snapshot!(company, admin, snapshot, limit: 1)
      expect(third[:status]).to eq("completed_with_exceptions")
      alpha = conversion_items(company, snapshot).find { |row| row.source_id == "1" }
      expect(alpha).to have_attributes(disposition: "unmatched", attempt_count: 1)

      in_company.call { TimekeepingWorkCategory.find_by!(name: "Alpha").update!(status: "archived", archived_at: Time.current, archived_by_user: admin) }
      fourth = convert_snapshot!(company, admin, snapshot, limit: 1)
      expect(fourth).to include(status: "completed", processed: 1)
      expect(conversion_items(company, snapshot).find { |row| row.source_id == "1" }).to have_attributes(disposition: "converted", attempt_count: 2)
    end
  end

  describe "location settings" do
    def settings(*rows) = rows.map { |id, key, value| rec.call("setting", aire_setting(id, key, value)) }

    it "converts a valid site and location rules even when the first location setting is unrecognized" do
      records = worker_rows + settings([ 80, "location_foo", "x" ], [ 81, "site_name", "Harbor Finch Cafe" ], [ 82, "location_latitude", "13.4443" ],
        [ 83, "location_longitude", "144.7937" ], [ 84, "location_radius_meters", "120" ], [ 85, "location_enforcement", "flag" ])
      snapshot, result = convert_ready!(records)
      expect(result[:status]).to eq("completed_with_exceptions")
      items = conversion_items(company, snapshot).select { |row| row.record_type == "setting" }.index_by(&:source_id)
      expect(items["80"]).to have_attributes(disposition: "unmatched", reason_code: "unrecognized_location_setting", owner: "operator")
      expect(items.slice("81", "82", "83", "84").values.map(&:disposition).uniq).to eq(%w[converted])
      expect(items["85"]).to have_attributes(disposition: "converted", target_type: "TimekeepingLocationPolicy")
      in_company.call do
        expect(TimekeepingSite.sole).to have_attributes(name: "Harbor Finch Cafe", geofence_radius_meters: 120)
        expect(TimekeepingLocationPolicy.sole.enforcement).to eq("flag")
      end

      # A retry reuses the site and rules the first attempt made.
      convert_snapshot!(company, admin, snapshot)
      expect(in_company.call { [ TimekeepingSite.count, TimekeepingLocationPolicy.count ] }).to eq([ 1, 1 ])
      expect(conversion_items(company, snapshot).find { |row| row.record_type == "setting" && row.source_id == "80" }).to have_attributes(disposition: "unmatched", attempt_count: 2)
    end

    it "converts the location rules when the site conflicts with a native site, and the site's settings stay unmatched" do
      in_company.call { TimekeepingSite.create!(company: company, name: "Harbor Finch Cafe", timezone: "Pacific/Guam", status: "active", created_by_user: admin) }
      records = worker_rows + settings([ 81, "site_name", "Harbor Finch Cafe" ], [ 82, "location_enforcement", "flag" ])
      snapshot, = convert_ready!(records)
      items = conversion_items(company, snapshot).select { |row| row.record_type == "setting" }.index_by(&:source_id)
      expect(items["81"]).to have_attributes(disposition: "unmatched", reason_code: "native_name_conflict")
      expect(items["82"]).to have_attributes(disposition: "converted", target_type: "TimekeepingLocationPolicy")
      expect(in_company.call { TimekeepingLocationPolicy.sole.enforcement }).to eq("flag")
    end

    it "converts a location rule on a retry once its blocking native rule is cleared, without making the site again" do
      in_company.call { TimekeepingLocationPolicy.create!(company: company, enforcement: "off", unavailable_action: "block", updated_by_user: admin) }
      records = worker_rows + settings([ 81, "site_name", "Harbor Finch Cafe" ], [ 82, "location_enforcement", "flag" ])
      snapshot, = convert_ready!(records)
      items = conversion_items(company, snapshot).select { |row| row.record_type == "setting" }.index_by(&:source_id)
      expect(items["81"]).to have_attributes(disposition: "converted", target_type: "TimekeepingSite")
      expect(items["82"]).to have_attributes(disposition: "unmatched", reason_code: "location_policy_not_converted")
      site_id = items["81"].target_id

      in_company.call { TimekeepingLocationPolicy.where(company_id: company.id).delete_all }
      retried = convert_snapshot!(company, admin, snapshot)

      expect(retried).to include(status: "completed")
      items = conversion_items(company, snapshot).select { |row| row.record_type == "setting" }.index_by(&:source_id)
      expect(items["81"]).to have_attributes(disposition: "converted", target_id: site_id, attempt_count: 1)
      expect(items["82"]).to have_attributes(disposition: "converted", target_type: "TimekeepingLocationPolicy", attempt_count: 2)
      in_company.call do
        expect(TimekeepingSite.where(name: "Harbor Finch Cafe").pluck(:id)).to eq([ site_id ])
        expect(TimekeepingLocationPolicy.sole.enforcement).to eq("flag")
      end
    end

    it "keeps the whole unit unmatched when nothing in it can convert" do
      records = worker_rows + settings([ 80, "location_foo", "x" ])
      snapshot, = convert_ready!(records)
      expect(conversion_items(company, snapshot).find { |row| row.record_type == "setting" }).to have_attributes(disposition: "unmatched", reason_code: "location_settings_incomplete")
      expect(in_company.call { [ TimekeepingSite.count, TimekeepingLocationPolicy.count ] }).to eq([ 0, 0 ])
    end

    describe "AIRE's live clock_in_location_* keys" do
      def live_location(enforced: "true")
        settings([ 91, "clock_in_location_name", "AIRE Services Guam" ], [ 92, "clock_in_location_latitude", "13.4787886" ],
          [ 93, "clock_in_location_longitude", "144.79611939999998" ], [ 94, "clock_in_location_radius_meters", "75" ],
          [ 95, "clock_in_location_enforced", enforced ])
      end

      it "converts all five into the site, its pin and a required location rule, and reconciles every one" do
        snapshot, result = convert_ready!(worker_rows + live_location + settings([ 96, "default_pay_period", "semimonthly" ]))
        expect(result[:status]).to eq("completed")
        items = conversion_items(company, snapshot).select { |row| row.record_type == "setting" }.index_by(&:source_id)
        expect(items.keys).to match_array(%w[91 92 93 94 95])
        expect(items.values.map(&:disposition).uniq).to eq(%w[converted])
        expect(items.slice("91", "92", "93", "94").values.map(&:target_type).uniq).to eq(%w[TimekeepingSite])
        expect(items["95"]).to have_attributes(target_type: "TimekeepingLocationPolicy")
        expect(items["95"].facts).to include("key" => "clock_in_location_enforced", "canonical_key" => "location_enforcement")
        in_company.call do
          site = TimekeepingSite.sole
          expect(site).to have_attributes(name: "AIRE Services Guam", geofence_radius_meters: 75, location_label: "Location from AIRE")
          # The native pin keeps six decimal places (about 10 cm).
          expect([ site.latitude, site.longitude ]).to eq([ BigDecimal("13.478789"), BigDecimal("144.796119") ])
          expect(TimekeepingLocationPolicy.sole).to have_attributes(enforcement: "require", unavailable_action: "block")
          # A worker converted after the site is assigned to it (Ana has an approval group, so she gets an assignment).
          assignment = TimekeepingWorkerAssignment.active.sole
          expect(assignment.employee_id).to eq(ana.id)
          expect(assignment.assignment_sites.sole).to have_attributes(site_id: site.id, is_primary: true)
        end

        report = reconcile(company, snapshot)
        expect(report[:entities].find { |row| row[:entity] == "sites_and_location_rules" }).to include(source_count: 5, converted: 5, unmatched: 0, unexplained_difference: 0)
        expect(report[:out_of_scope][:record_counts]).to include("setting_not_location" => 1)
        expect(report).to include(reconciled: true, unexplained_difference_total: 0)
      end

      it "reads clock_in_location_enforced false as location rules that are off" do
        convert_ready!(worker_rows + live_location(enforced: "false"))
        expect(in_company.call { TimekeepingLocationPolicy.sole.enforcement }).to eq("off")
      end

      it "refuses an enforced value that is not true or false" do
        snapshot, = convert_ready!(worker_rows + live_location(enforced: "sometimes"))
        items = conversion_items(company, snapshot).select { |row| row.record_type == "setting" }.index_by(&:source_id)
        expect(items["95"]).to have_attributes(disposition: "unmatched", reason_code: "location_enforcement_invalid", owner: "source_data")
        expect(items["91"]).to have_attributes(disposition: "converted", target_type: "TimekeepingSite")
      end

      # AIRE stores the text "true" or "false"; anything else is refused rather than guessed at.
      [ "TRUE", true, " true" ].each do |enforced|
        it "refuses clock_in_location_enforced #{enforced.inspect}" do
          snapshot, = convert_ready!(worker_rows + live_location(enforced: enforced))
          item = conversion_items(company, snapshot).find { |row| row.record_type == "setting" && row.source_id == "95" }
          expect(item).to have_attributes(disposition: "unmatched", reason_code: "location_enforcement_invalid", owner: "source_data")
          expect(in_company.call { TimekeepingLocationPolicy.count }).to eq(0)
        end
      end

      it "refuses a native enforcement word on clock_in_location_enforced, which only carries true or false" do
        snapshot, = convert_ready!(worker_rows + live_location(enforced: "flag"))
        items = conversion_items(company, snapshot).select { |row| row.record_type == "setting" }.index_by(&:source_id)
        expect(items["95"]).to have_attributes(disposition: "unmatched", reason_code: "location_enforcement_invalid", owner: "source_data")
        expect(items["91"]).to have_attributes(disposition: "converted", target_type: "TimekeepingSite")
        expect(in_company.call { TimekeepingLocationPolicy.count }).to eq(0)
      end

      it "refuses an out-of-range pin as a site problem and still converts the location rule" do
        records = worker_rows + settings([ 91, "clock_in_location_name", "AIRE Services Guam" ], [ 92, "clock_in_location_latitude", "91" ],
          [ 93, "clock_in_location_longitude", "144.79611939999998" ], [ 94, "clock_in_location_radius_meters", "75" ], [ 95, "clock_in_location_enforced", "true" ])
        snapshot, result = convert_ready!(records)
        expect(result[:status]).to eq("completed_with_exceptions")
        items = conversion_items(company, snapshot).select { |row| row.record_type == "setting" }.index_by(&:source_id)
        %w[91 92 93 94].each do |id|
          expect(items[id]).to have_attributes(disposition: "unmatched", reason_code: "site_invalid", owner: "source_data")
        end
        expect(items["92"].reason).to include("Latitude must be between -90 and 90")
        expect(items["95"]).to have_attributes(disposition: "converted", target_type: "TimekeepingLocationPolicy")
        expect(in_company.call { [ TimekeepingSite.count, TimekeepingLocationPolicy.sole.enforcement ] }).to eq([ 0, "require" ])
      end

      it "compares names as text, so \"01\" and \"1\" are two different site names" do
        snapshot, = convert_ready!(worker_rows + settings([ 91, "clock_in_location_name", "01" ], [ 97, "site_name", "1" ], [ 95, "clock_in_location_enforced", "true" ]))
        items = conversion_items(company, snapshot).select { |row| row.record_type == "setting" }.index_by(&:source_id)
        expect(items["91"]).to have_attributes(disposition: "unmatched", reason_code: "location_setting_conflict")
        expect(items["97"]).to have_attributes(disposition: "unmatched", reason_code: "location_setting_conflict")
        expect(in_company.call { TimekeepingSite.count }).to eq(0)
      end

      it "uses the canonical key when both names carry the same value" do
        snapshot, result = convert_ready!(worker_rows + live_location + settings([ 97, "site_name", "AIRE Services Guam" ], [ 98, "location_radius_meters", "75.0" ]))
        expect(result[:status]).to eq("completed")
        expect(conversion_items(company, snapshot).select { |row| row.record_type == "setting" }.map(&:disposition).uniq).to eq(%w[converted])
        expect(in_company.call { TimekeepingSite.sole.name }).to eq("AIRE Services Guam")
      end

      it "fails closed on the site when the two names disagree, and still converts the location rule" do
        snapshot, = convert_ready!(worker_rows + live_location + settings([ 97, "site_name", "Harbor Finch Cafe" ]))
        items = conversion_items(company, snapshot).select { |row| row.record_type == "setting" }.index_by(&:source_id)
        %w[91 92 93 94 97].each do |id|
          expect(items[id]).to have_attributes(disposition: "unmatched", reason_code: "location_setting_conflict", owner: "source_data")
        end
        expect(items["95"]).to have_attributes(disposition: "converted", target_type: "TimekeepingLocationPolicy")
        expect(in_company.call { [ TimekeepingSite.count, TimekeepingLocationPolicy.sole.enforcement ] }).to eq([ 0, "require" ])
      end

      it "fails closed on the rule when clock_in_location_enforced disagrees with location_enforcement" do
        snapshot, = convert_ready!(worker_rows + live_location + settings([ 97, "location_enforcement", "flag" ]))
        items = conversion_items(company, snapshot).select { |row| row.record_type == "setting" }.index_by(&:source_id)
        expect(items["95"]).to have_attributes(disposition: "unmatched", reason_code: "location_setting_conflict")
        expect(items["97"]).to have_attributes(disposition: "unmatched", reason_code: "location_setting_conflict")
        expect(items["91"]).to have_attributes(disposition: "converted", target_type: "TimekeepingSite")
        expect(in_company.call { TimekeepingLocationPolicy.count }).to eq(0)
      end
    end

    it "names an unavailable action that is not block or flag instead of failing the record" do
      records = worker_rows + settings([ 81, "site_name", "Harbor Finch Cafe" ], [ 82, "location_enforcement", "flag" ], [ 83, "location_unavailable_action", "ignore" ])
      snapshot, = convert_ready!(records)
      items = conversion_items(company, snapshot).select { |row| row.record_type == "setting" }.index_by(&:source_id)
      expect(items["81"]).to have_attributes(disposition: "converted")
      expect(items["82"]).to have_attributes(disposition: "unmatched", reason_code: "location_unavailable_action_invalid", owner: "source_data")
      expect(items["83"]).to have_attributes(disposition: "unmatched", reason_code: "location_unavailable_action_invalid")
      expect(items.values.map(&:disposition)).not_to include("failed")
      expect(in_company.call { TimekeepingLocationPolicy.count }).to eq(0)
    end
  end

  describe "native keys" do
    let(:converter) { ExternalWorkforceHistory::Conversion::Converters::Base.new(nil) }

    it "keeps the suffix of a key whose source id is near the 128 character limit" do
      long = ExternalWorkforceSnapshotRecord.new(source_id: "7" * 126)
      keys = [ "in", "out", 1, 2 ].map { |suffix| converter.send(:native_key, "te", long, suffix) }
      expect(keys.map(&:length)).to all(be <= 128)
      expect(keys.uniq.size).to eq(4)
      expect(keys.first).to end_with("-in")
      expect(keys.last).to end_with("-2")
    end

    it "leaves a short key readable and distinguishes two long ids that share a prefix" do
      expect(converter.send(:native_key, "te", ExternalWorkforceSnapshotRecord.new(source_id: "501"), "in")).to eq("ext-aire-te-501-in")
      a = converter.send(:native_key, "te", ExternalWorkforceSnapshotRecord.new(source_id: "a" * 120 + "1"), "in")
      b = converter.send(:native_key, "te", ExternalWorkforceSnapshotRecord.new(source_id: "a" * 120 + "2"), "in")
      expect(a).not_to eq(b)
    end
  end
end
