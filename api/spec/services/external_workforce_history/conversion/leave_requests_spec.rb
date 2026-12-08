# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Converting historical leave and schedules (p3.13 / #886)" do
  include ExternalWorkforceConversionHelpers

  let(:organization) { create(:organization) }
  let(:company) { aire_demo_company(organization: organization) }
  let(:admin) { create(:user, role: :org_admin, organization: organization, company: company, clerk_id: "user_leave_admin") }
  let!(:ana) { create(:employee, company: company, first_name: "Ana", last_name: "Cruz") }
  let(:rec) { ->(type, payload) { bundle_record(type, payload) } }
  let(:in_company) { ->(&block) { TenantScope.with_company(company.id, &block) } }
  let(:ana_row) { aire_worker(11, first_name: "Ana", last_name: "Cruz", uuid: "11111111-1111-4111-8111-111111111111") }

  before { enable_phone_clock_for!(company, admin) }

  def convert!(records, login: false)
    snapshot = import_history!(company, admin, [ rec.call("worker", ana_row) ] + records)
    match_worker!(company, admin, 11, ana)
    link_login!(company, ana, "ana.login@harborfinch.test") if login
    convert_snapshot!(company, admin, snapshot)
    snapshot
  end

  def item(snapshot, type, id)
    conversion_items(company, snapshot).find { |row| row.record_type == type && row.source_id == id.to_s }
  end

  def leave(id, **attrs)
    aire_leave_request(id, user_id: 11, **attrs.slice(:leave_type, :status)).merge(attrs.except(:leave_type, :status).stringify_keys)
  end

  describe "an open Other leave request (J2)" do
    let(:records) do
      [
        rec.call("leave_request", leave(71, leave_type: "other", status: "pending", "reason" => "Family funeral overseas", "created_at" => "2026-12-01T01:00:00.000Z")),
        rec.call("audit_log", aire_leave_audit(1001, 71, action: "leave_request.created", occurred_at: "2026-12-01T01:00:00.000Z", user_id: 11)),
        rec.call("audit_log", aire_leave_audit(1002, 71, action: "leave_request.approved", occurred_at: "2026-12-02T01:00:00.000Z", note: "Looks fine")),
        rec.call("audit_log", aire_leave_audit(1003, 71, action: "leave_request.decision_undone", occurred_at: "2026-12-03T01:00:00.000Z", note: "Roster changed")),
        rec.call("audit_log", aire_leave_audit(1004, 72, action: "leave_request.approved", occurred_at: "2026-12-03T01:00:00.000Z")),
        rec.call("schedule", aire_schedule(51, user_id: 11, work_date: "2026-12-22")),
        rec.call("schedule", aire_schedule(52, user_id: 11, work_date: "2026-12-23")),
        rec.call("schedule", aire_schedule(53, user_id: 11, work_date: "2026-12-30"))
      ]
    end

    it "converts, then traces its decision history and the schedules covering its dates" do
      snapshot = convert!(records, login: true)
      leave_item = item(snapshot, "leave_request", 71)
      expect(leave_item).to have_attributes(disposition: "converted", target_type: "TimekeepingLeaveRequest")
      expect(leave_item.facts).to include("leave_type" => "other", "status" => "pending", "other_description" => "Family funeral overseas",
        "history_source" => "audit_logs", "event_count" => 3)

      trace = in_company.call do
        run = ExternalWorkforceConversionRun.find_by!(snapshot_id: snapshot.id)
        ExternalWorkforceHistory::Conversion::Workspace.new.leave_trace(company: company, run_id: run.id, source_id: "71")
      end
      expect(trace[:leave_request]).to include(source_id: "71", leave_type: "other", status: "pending", other_description: "Family funeral overseas")
      expect(trace[:leave_request][:native]).to include(status: "pending", version: 2, other_description: "Family funeral overseas",
        start_date: "2026-12-22", end_date: "2026-12-23")
      expect(trace[:decision_history].map { |event| [ event[:version], event[:event_type], event[:from_status], event[:to_status] ] }).to eq(
        [ [ 0, "submitted", nil, "pending" ], [ 1, "approved", "pending", "approved" ], [ 2, "decision_undone", "approved", "pending" ] ]
      )
      expect(trace[:decision_history].map { |event| event[:reason] }).to eq([ nil, "Looks fine", "Roster changed" ])
      expect(trace[:source_audit_entries].map { |entry| entry[:source_id] }).to eq(%w[1001 1002 1003])
      expect(trace[:source_audit_entries].map { |entry| entry[:event_type] }).to eq([ nil, "approved", "decision_undone" ])
      expect(trace[:evidence]).to include(payload_sha256: leave_item.payload_sha256, checksum_verified: true)
      expect(trace[:schedule_links].map { |link| [ link[:schedule_source_id], link[:work_date], link[:schedule_disposition] ] }).to contain_exactly(
        %w[51 2026-12-22 converted], %w[52 2026-12-23 converted]
      )
      expect(trace[:schedule_links].map { |link| link[:scheduled_shift_id] }).to all(be_present)
      # The audit entry for another request is not part of this one's history, and not converted either.
      expect(item(snapshot, "audit_log", 1004)).to have_attributes(disposition: "unmatched", reason_code: "leave_request_missing")
    end

    it "keeps the source decision history traceable when the worker has no Payroll sign-in to author reviewer events" do
      snapshot = convert!(records)
      leave_item = item(snapshot, "leave_request", 71)
      expect(leave_item).to have_attributes(disposition: "converted")
      expect(leave_item.facts).to include("history_source" => "synthesized_no_distinct_reviewer", "event_count" => 1)
      trace = in_company.call do
        run = ExternalWorkforceConversionRun.find_by!(snapshot_id: snapshot.id)
        ExternalWorkforceHistory::Conversion::Workspace.new.leave_trace(company: company, run_id: run.id, source_id: "71")
      end
      expect(trace[:decision_history].map { |event| event[:event_type] }).to eq(%w[submitted])
      expect(trace[:source_audit_entries].map { |entry| entry[:action] }).to eq(%w[leave_request.created leave_request.approved leave_request.decision_undone])
      expect(trace[:schedule_links].size).to eq(2)
    end

    it "lists open Other requests for the finder" do
      snapshot = convert!(records)
      list = in_company.call do
        run = ExternalWorkforceConversionRun.find_by!(snapshot_id: snapshot.id)
        ExternalWorkforceHistory::Conversion::Workspace.new.leave_requests(company: company, run_id: run.id, status: "pending", leave_type: "other")
      end
      expect(list[:leave_requests].map { |row| row[:source_id] }).to eq(%w[71])
    end

    it "falls back to a synthesized history when the audit trail does not form a valid chain" do
      broken = records.reject { |row| row["source_id"] == "1003" } + [
        rec.call("audit_log", aire_leave_audit(1005, 71, action: "leave_request.cancelled", occurred_at: "2026-12-04T01:00:00.000Z"))
      ]
      snapshot = convert!(broken, login: true)
      expect(item(snapshot, "leave_request", 71).facts).to include("history_source" => "synthesized", "event_count" => 1)
      expect(in_company.call { TimekeepingLeaveRequestEvent.order(:version).pluck(:event_type) }).to eq(%w[submitted])
    end
  end

  describe "decided leave" do
    it "needs the worker's Payroll sign-in so the request is decided by someone else" do
      snapshot = convert!([ rec.call("leave_request", leave(73, status: "approved", "reviewed_by_id" => 3, "reviewed_at" => "2026-12-02T01:00:00.000Z")) ])
      expect(item(snapshot, "leave_request", 73)).to have_attributes(disposition: "unmatched", reason_code: "worker_login_required_for_decision", owner: "worker_mapping")
      expect(in_company.call { TimekeepingLeaveRequest.count }).to eq(0)
    end

    it "converts approved, declined and cancelled requests with their decisions once the worker has a sign-in" do
      records = [
        rec.call("leave_request", leave(73, status: "approved", leave_type: "vacation", "reviewed_by_id" => 3, "reviewed_at" => "2026-12-02T01:00:00.000Z", "review_note" => "Enjoy")),
        rec.call("leave_request", leave(74, status: "denied", leave_type: "sick", "start_date" => "2026-12-26", "end_date" => "2026-12-26", "reviewed_by_id" => 3,
          "reviewed_at" => "2026-12-02T02:00:00.000Z")),
        rec.call("leave_request", leave(75, status: "cancelled", leave_type: "personal", "start_date" => "2026-12-28", "end_date" => "2026-12-28",
          "cancelled_by_id" => 11, "cancelled_at" => "2026-12-03T02:00:00.000Z"))
      ]
      snapshot = convert!(records, login: true)
      login_user = in_company.call { EmployeeAccountLink.sole.user_id }
      in_company.call do
        approved = TimekeepingLeaveRequest.find(item(snapshot, "leave_request", 73).target_id)
        expect(approved).to have_attributes(status: "approved", leave_type: "vacation", decided_by_user_id: admin.id, requested_by_user_id: login_user,
          decision_reason: "Enjoy", version: 1)
        expect(approved.decided_at).to eq(Time.utc(2026, 12, 2, 1, 0))
        declined = TimekeepingLeaveRequest.find(item(snapshot, "leave_request", 74).target_id)
        expect(declined).to have_attributes(status: "declined", decision_reason: "No reason recorded in the source")
        expect(declined.events.pluck(:event_type)).to eq(%w[submitted declined])
        cancelled = TimekeepingLeaveRequest.find(item(snapshot, "leave_request", 75).target_id)
        expect(cancelled).to have_attributes(status: "cancelled", cancelled_by_user_id: login_user)
        expect(cancelled.events.pluck(:event_type)).to eq(%w[submitted cancelled])
        # No leave balance, schedule or sign-in changes.
        expect(TimekeepingScheduledShift.count).to eq(0)
        expect(EmployeeAccountLink.count).to eq(1)
      end
    end

    it "keeps approved leave that falls on a schedule as a named conflict instead of clearing the schedule" do
      records = [
        rec.call("leave_request", leave(73, status: "approved", leave_type: "vacation", "reviewed_by_id" => 3, "reviewed_at" => "2026-12-02T01:00:00.000Z")),
        rec.call("schedule", aire_schedule(51, user_id: 11, work_date: "2026-12-22")),
        rec.call("schedule", aire_schedule(54, user_id: 11, work_date: "2026-12-30"))
      ]
      snapshot = convert!(records, login: true)
      expect(item(snapshot, "leave_request", 73)).to have_attributes(disposition: "converted")
      conflict = item(snapshot, "schedule", 51)
      expect(conflict).to have_attributes(disposition: "unmatched", reason_code: "overlaps_approved_leave", owner: "operator")
      expect(item(snapshot, "schedule", 54)).to have_attributes(disposition: "converted")
      in_company.call do
        link = ExternalWorkforceConversionLink.find_by!(link_type: "leave_schedule_cover", to_item_id: conflict.id)
        expect(link.details).to include("work_date" => "2026-12-22", "schedule_disposition" => "unmatched", "schedule_reason_code" => "overlaps_approved_leave")
      end
    end

    it "names the native scheduled shifts an approved leave request conflicts with" do
      in_company.call do
        subject = TimekeepingClockSubject.create!(company: company, subject_kind: "employee", employee: ana)
        TimekeepingScheduledShift.create!(company: company, clock_subject: subject, employee: ana, work_date: Date.new(2026, 12, 22), timezone: "Pacific/Guam",
          starts_at: Time.utc(2026, 12, 21, 22), ends_at: Time.utc(2026, 12, 22, 6), created_by_user: admin)
      end
      snapshot = convert!([ rec.call("leave_request", leave(73, status: "approved", leave_type: "vacation", "reviewed_by_id" => 3, "reviewed_at" => "2026-12-02T01:00:00.000Z")) ], login: true)
      row = item(snapshot, "leave_request", 73)
      expect(row).to have_attributes(disposition: "unmatched", reason_code: "leave_conflicts_with_scheduled_shift")
      expect(row.facts["conflicting_scheduled_shift_ids"].size).to eq(1)
    end

    it "does not double-book a worker's pending or approved leave" do
      records = [ rec.call("leave_request", leave(71, leave_type: "vacation", status: "pending")),
                  rec.call("leave_request", leave(72, leave_type: "sick", status: "pending", "start_date" => "2026-12-23", "end_date" => "2026-12-24")) ]
      snapshot = convert!(records)
      expect(item(snapshot, "leave_request", 71)).to have_attributes(disposition: "converted")
      clash = item(snapshot, "leave_request", 72)
      expect(clash).to have_attributes(disposition: "unmatched", reason_code: "overlapping_leave_request")
      expect(clash.facts["conflicting_leave_request_ids"]).to eq([ item(snapshot, "leave_request", 71).target_id ])
    end
  end

  describe "leave that cannot convert" do
    it "refuses an Other request with no reason and an unknown leave type" do
      records = [
        rec.call("leave_request", leave(76, leave_type: "other", status: "pending", "reason" => "")),
        rec.call("leave_request", leave(77, leave_type: "jury", status: "pending", "start_date" => "2027-01-04", "end_date" => "2027-01-04"))
      ]
      snapshot = convert!(records)
      expect(item(snapshot, "leave_request", 76)).to have_attributes(disposition: "unmatched", reason_code: "other_description_missing", owner: "source_data")
      expect(item(snapshot, "leave_request", 77)).to have_attributes(disposition: "unmatched", reason_code: "leave_type_unsupported")
    end
  end

  it "keeps schedules and presets with their source facts and refuses an overlapping or invalid one" do
    records = [
      rec.call("schedule", aire_schedule(60, user_id: 11, work_date: "2027-01-05", start_time: "22:00:00", end_time: "06:00:00", notes: "Night cover", created_by_id: 9)),
      rec.call("schedule", aire_schedule(61, user_id: 11, work_date: "2027-01-05", start_time: "23:00:00", end_time: "03:00:00")),
      rec.call("schedule", aire_schedule(62, user_id: 11, work_date: "2027-01-07", start_time: "08:00:00", end_time: "08:00:00")),
      rec.call("schedule_time_preset", aire_preset(81, label: "Night", start_time: "2000-01-01T22:00:00.000Z", end_time: "2000-01-01T06:00:00.000Z", position: 3)),
      rec.call("schedule_time_preset", aire_preset(82, label: "Broken", start_time: "09:00:00", end_time: "09:00:00"))
    ]
    snapshot = convert!(records)
    night = item(snapshot, "schedule", 60)
    expect(night.facts).to include("source_created_by_id" => 9, "notes" => "Night cover")
    in_company.call do
      shift = TimekeepingScheduledShift.find(night.target_id)
      expect(shift.ends_at - shift.starts_at).to eq(8.hours)
      preset = TimekeepingSchedulePreset.find(item(snapshot, "schedule_time_preset", 81).target_id)
      expect(preset).to have_attributes(crosses_midnight: true, start_time_minutes: 1320, end_time_minutes: 360)
    end
    expect(item(snapshot, "schedule", 61)).to have_attributes(disposition: "unmatched", reason_code: "overlapping_scheduled_shift")
    expect(item(snapshot, "schedule", 62)).to have_attributes(disposition: "unmatched", reason_code: "schedule_window_invalid", owner: "source_data")
    expect(item(snapshot, "schedule_time_preset", 82)).to have_attributes(disposition: "unmatched", reason_code: "preset_window_invalid")
  end

  def trace(snapshot, source_id)
    in_company.call do
      run = ExternalWorkforceConversionRun.find_by!(snapshot_id: snapshot.id)
      ExternalWorkforceHistory::Conversion::Workspace.new.leave_trace(company: company, run_id: run.id, source_id: source_id.to_s)
    end
  end

  def native_scheduled_shift!(date, starts_at:, ends_at:)
    in_company.call do
      subject = TimekeepingClockSubject.find_or_create_by!(company: company, subject_kind: "employee", employee: ana)
      TimekeepingScheduledShift.create!(company: company, clock_subject: subject, employee: ana, work_date: date, timezone: "Pacific/Guam",
        starts_at: starts_at, ends_at: ends_at, created_by_user: admin)
    end
  end

  describe "the reviewer's reason and status change" do
    let(:approved_leave) do
      leave(73, status: "approved", leave_type: "vacation", "reviewed_by_id" => 3, "reviewed_at" => "2026-12-02T01:00:00.000Z", "review_note" => "Enjoy")
    end

    it "uses the new review note when the audit entry records a changed note as [old, new]" do
      changed = aire_leave_audit(2001, 73, action: "leave_request.approved", occurred_at: "2026-12-02T01:00:00.000Z")
        .merge("changes_made" => { "status" => %w[pending approved], "review_note" => [ "old note", "new note" ] })
      snapshot = convert!([ rec.call("leave_request", approved_leave), rec.call("audit_log", changed) ], login: true)
      expect(item(snapshot, "leave_request", 73).facts).to include("history_source" => "audit_logs")
      expect(trace(snapshot, 73)[:decision_history].map { |event| event[:reason] }).to eq([ nil, "new note" ])
      expect(in_company.call { TimekeepingLeaveRequest.find(item(snapshot, "leave_request", 73).target_id).decision_reason }).to eq("new note")
    end

    it "keeps each audit entry's reason and status change in the trace when no distinct reviewer could author the events" do
      records = [
        rec.call("leave_request", leave(71, leave_type: "other", status: "pending", "reason" => "Family funeral overseas", "created_at" => "2026-12-01T01:00:00.000Z")),
        rec.call("audit_log", aire_leave_audit(1001, 71, action: "leave_request.created", occurred_at: "2026-12-01T01:00:00.000Z", user_id: 11)),
        rec.call("audit_log", aire_leave_audit(1002, 71, action: "leave_request.approved", occurred_at: "2026-12-02T01:00:00.000Z", note: "Looks fine")),
        rec.call("audit_log", aire_leave_audit(1003, 71, action: "leave_request.decision_undone", occurred_at: "2026-12-03T01:00:00.000Z", note: "Roster changed"))
      ]
      snapshot = convert!(records)
      expect(item(snapshot, "leave_request", 71).facts).to include("history_source" => "synthesized_no_distinct_reviewer")
      entries = trace(snapshot, 71)[:source_audit_entries]
      expect(entries.map { |entry| entry[:reason] }).to eq([ nil, "Looks fine", "Roster changed" ])
      expect(entries.map { |entry| entry[:target_status] }).to eq([ nil, "approved", "pending" ])
    end
  end

  describe "history source" do
    it "is synthesized, not audit_logs, when no audit entry contributed to the history" do
      snapshot = convert!([ rec.call("leave_request", leave(78, leave_type: "vacation", status: "pending")) ])
      expect(item(snapshot, "leave_request", 78).facts).to include("history_source" => "synthesized", "event_count" => 1)
    end

    it "is audit_logs when at least one entry is a step in the history" do
      records = [ rec.call("leave_request", leave(79, leave_type: "vacation", status: "cancelled", "cancelled_by_id" => 11, "cancelled_at" => "2026-12-03T01:00:00.000Z")),
                  rec.call("audit_log", aire_leave_audit(2002, 79, action: "leave_request.cancelled", occurred_at: "2026-12-03T01:00:00.000Z", user_id: 11)) ]
      snapshot = convert!(records)
      expect(item(snapshot, "leave_request", 79).facts).to include("history_source" => "audit_logs", "event_count" => 2)
    end
  end

  describe "a pending request whose history passed through an approval that was undone" do
    let(:records) do
      [
        rec.call("leave_request", leave(71, leave_type: "vacation", status: "pending", "created_at" => "2026-12-01T01:00:00.000Z")),
        rec.call("audit_log", aire_leave_audit(1002, 71, action: "leave_request.approved", occurred_at: "2026-12-02T01:00:00.000Z", note: "Looks fine")),
        rec.call("audit_log", aire_leave_audit(1003, 71, action: "leave_request.decision_undone", occurred_at: "2026-12-03T01:00:00.000Z", note: "Roster changed"))
      ]
    end

    it "converts as pending instead of being refused for a native scheduled shift the undone approval would have overlapped" do
      native_scheduled_shift!(Date.new(2026, 12, 22), starts_at: Time.utc(2026, 12, 21, 22), ends_at: Time.utc(2026, 12, 22, 6))
      snapshot = convert!(records, login: true)
      row = item(snapshot, "leave_request", 71)
      expect(row).to have_attributes(disposition: "converted")
      expect(row.facts).to include("history_source" => "synthesized_scheduled_shift_overlap", "status" => "pending")
      expect(in_company.call { TimekeepingLeaveRequest.sole }).to have_attributes(status: "pending")
      expect(in_company.call { TimekeepingLeaveRequestEvent.pluck(:event_type) }).to eq(%w[submitted])
      expect(item(snapshot, "audit_log", 1002)).to have_attributes(disposition: "converted")
    end

    it "replays the approval and its undo as written when no scheduled shift is in the way" do
      snapshot = convert!(records, login: true)
      expect(item(snapshot, "leave_request", 71).facts).to include("history_source" => "audit_logs", "event_count" => 3)
    end

    it "still refuses a request that ends approved over a scheduled shift" do
      native_scheduled_shift!(Date.new(2026, 12, 22), starts_at: Time.utc(2026, 12, 21, 22), ends_at: Time.utc(2026, 12, 22, 6))
      snapshot = convert!([ rec.call("leave_request", leave(73, status: "approved", leave_type: "vacation", "reviewed_by_id" => 3, "reviewed_at" => "2026-12-02T01:00:00.000Z")) ], login: true)
      expect(item(snapshot, "leave_request", 73)).to have_attributes(disposition: "unmatched", reason_code: "leave_conflicts_with_scheduled_shift")
    end
  end

  describe "the schedules that cover a leave request" do
    it "shows the scheduled shift of a covering schedule that converted on a later attempt" do
      shift = native_scheduled_shift!(Date.new(2026, 12, 22), starts_at: Time.utc(2026, 12, 21, 22), ends_at: Time.utc(2026, 12, 22, 6))
      records = [ rec.call("leave_request", leave(71, leave_type: "vacation", status: "pending")), rec.call("schedule", aire_schedule(51, user_id: 11, work_date: "2026-12-22")) ]
      snapshot = convert!(records)
      expect(item(snapshot, "schedule", 51)).to have_attributes(disposition: "unmatched", reason_code: "overlapping_scheduled_shift")
      first = trace(snapshot, 71)[:schedule_links].sole
      expect(first).to include(schedule_source_id: "51", schedule_disposition: "unmatched", scheduled_shift_id: nil)

      in_company.call { shift.update_columns(status: "cleared", cleared_at: Time.current, cleared_by_user_id: admin.id, clear_reason: "Operator cleared it") }
      convert_snapshot!(company, admin, snapshot)
      converted = item(snapshot, "schedule", 51)
      expect(converted).to have_attributes(disposition: "converted", target_type: "TimekeepingScheduledShift")
      link = trace(snapshot, 71)[:schedule_links].sole
      expect(link).to include(schedule_disposition: "converted", scheduled_shift_id: converted.target_id)
    end
  end
end
